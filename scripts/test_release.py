"""Exercise release policy and integrity checks without network access."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import release

VERSION = "0.10.0"
TAG = "v" + VERSION
SECTION = "## [0.10.0] - 2026-12-16\n\n### Added\n\n- Downloads.\n"
CHANGELOG = "## [Unreleased]\n\n" + SECTION + "\n## [0.9.0] - 2026-12-16\n\n- Older notes.\n"


class NotesTests(unittest.TestCase):
    def test_only_newest_dated_section(self):
        self.assertEqual(release.notes(CHANGELOG, VERSION), SECTION)

    def test_wrong_unreleased_empty_duplicate_or_invalid_sections(self):
        for bad in (
            CHANGELOG.replace("Unreleased]", "Unreleased]\n\n- More work."),
            CHANGELOG.replace("0.10.0", "0.11.0"),
            CHANGELOG.replace("2026-12-16", "2026-02-31"),
            CHANGELOG.replace("### Added\n\n- Downloads.", ""),
            CHANGELOG.replace("0.9.0", "0.10.0"),
            CHANGELOG.replace("0.9.0", "0.11.0"),
        ):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                release.notes(bad, VERSION)


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name) / "repo"
        self.root.mkdir()
        self.out = self.root.parent / "artifacts"
        self.out.mkdir()
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.name", "Test")
        self.git("config", "user.email", "test@example.invalid")
        (self.root / "build.zig.zon").write_text(
            '.{\n    .version = "0.10.0",\n    .minimum_zig_version = "0.17.1",\n}\n'
        )
        (self.root / "CHANGELOG.md").write_text(CHANGELOG)
        (self.root / "LICENSE").write_text("test license")
        self.git("add", ".")
        self.git("commit", "-qm", "Candidate", "--no-gpg-sign")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.git("tag", "--no-sign", "-a", TAG, "-m", TAG)
        self.revision = self.git("rev-parse", "HEAD")

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.root, text=True).strip()

    def test_annotated_tag_on_main(self):
        self.assertEqual(release.candidate(self.root, TAG), (VERSION, self.revision))

    def test_wrong_or_noncanonical_tag(self):
        for tag in ("v0.10.1", "v0.010.0", "0.10.0", "v0.10.0-rc.1"):
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                release.candidate(self.root, tag)

    def test_rehearsal_requires_notes_for_an_untagged_version(self):
        self.git("tag", "-d", TAG)
        (self.root / "CHANGELOG.md").write_text(CHANGELOG.replace("0.10.0", "0.10.1"))
        self.git("commit", "-qam", "Version mismatch", "--no-gpg-sign")
        with self.assertRaisesRegex(ValueError, "latest changelog"):
            release.preflight(self.root)

    def test_prevent_duplicate_native_coverage(self):
        with self.assertRaisesRegex(ValueError, "runner"):
            release.smoke(self.out, VERSION, "wrong_platform")

    def test_rehearsal_requires_no_tag_and_creates_none(self):
        self.git("tag", "-d", TAG)
        self.assertEqual(release.candidate(self.root), (VERSION, self.revision))
        self.assertEqual(self.git("tag"), "")
        with self.assertRaises(ValueError):
            release.candidate(self.root, TAG)

    def test_refuse_dirty_checkout(self):
        (self.root / "extra").touch()
        with self.assertRaises(ValueError):
            release.candidate(self.root, TAG)

    def test_refuse_non_main_commit_and_wrong_head(self):
        self.git("commit", "-qm", "More", "--allow-empty", "--no-gpg-sign")
        with self.assertRaises(ValueError):
            release.candidate(self.root, TAG)
        self.git("tag", "--no-sign", "-f", TAG)
        with self.assertRaises(ValueError):
            release.candidate(self.root, TAG)

    def test_refuse_older_release(self):
        self.git("tag", "--no-sign", "v0.11.0")
        with self.assertRaises(ValueError):
            release.candidate(self.root, TAG)

    def assets(self):
        fixtures = {
            "linux_amd64": b"\x7fELF\x02\x01" + bytes(12) + b"\x3e\x00",
            "linux_arm64": b"\x7fELF\x02\x01" + bytes(12) + b"\xb7\x00",
            "darwin_amd64": b"\xcf\xfa\xed\xfe\x07\x00\x00\x01",
            "darwin_arm64": b"\xcf\xfa\xed\xfe\x0c\x00\x00\x01",
        }
        for name, prefix in fixtures.items():
            (self.out / f"coppiz_{VERSION}_{name}").write_bytes(prefix + bytes(80))
        release.write_metadata(self.root, self.out, VERSION, self.revision)
        release.verify(self.root, self.out, VERSION, self.revision)

    def test_changed_binary_or_manifest(self):
        self.assets()
        binary = self.out / "coppiz_0.10.0_linux_amd64"
        binary.write_bytes(binary.read_bytes() + b"added")
        with self.assertRaises(ValueError):
            release.verify(self.root, self.out, VERSION, self.revision)
        (self.out / "checksums.txt").write_text(release.checksums(self.out, VERSION))
        with self.assertRaises(ValueError):
            release.verify(self.root, self.out, VERSION, "0" * 40)

    def test_rehashed_wrong_architecture(self):
        self.assets()
        arm = self.out / "coppiz_0.10.0_darwin_arm64"
        arm.write_bytes((self.out / "coppiz_0.10.0_darwin_amd64").read_bytes())
        (self.out / "checksums.txt").write_text(release.checksums(self.out, VERSION))
        with self.assertRaises(ValueError):
            release.verify(self.root, self.out, VERSION, self.revision)

    def test_unexpected_missing_or_symlink_files(self):
        self.assets()
        extra = self.out / ".unwanted"
        extra.touch()
        with self.assertRaises(ValueError):
            release.verify(self.root, self.out, VERSION, self.revision)
        extra.unlink()
        license_file = self.out / "LICENSE"
        license_file.unlink()
        with self.assertRaises(ValueError):
            release.verify(self.root, self.out, VERSION, self.revision)
        license_file.symlink_to(self.root / "LICENSE")
        with self.assertRaises(ValueError):
            release.verify(self.root, self.out, VERSION, self.revision)

    def test_publication_requires_matching_push_and_remote_tag_object(self):
        script = Path(__file__).with_name("publish.sh").resolve()
        fake = self.root.parent / "gh"
        fake.write_text(
            '#!/bin/sh\ncase "$1" in\n'
            'api) echo "$REMOTE_TAG" ;;\n'
            'release) printf "%s\\n" "$@" > "$RUNNER_TEMP/call" ;;\n'
            "*) exit 1 ;;\nesac\n"
        )
        fake.chmod(0o755)
        env = os.environ | {
            "PATH": str(fake.parent) + os.pathsep + os.environ["PATH"],
            "GITHUB_EVENT_NAME": "push",
            "GITHUB_REF": "refs/tags/" + TAG,
            "GITHUB_REF_NAME": TAG,
            "GITHUB_SHA": self.revision,
            "GITHUB_REPOSITORY": "test/project",
            "RUNNER_TEMP": str(fake.parent),
            "REMOTE_TAG": self.git("rev-parse", TAG),
        }
        self.assets()
        (fake.parent / "notes.md").write_text(SECTION)
        call = fake.parent / "call"
        for field, bad in (
            ("GITHUB_EVENT_NAME", "pull_request"),
            ("GITHUB_REF", "refs/heads/main"),
            ("GITHUB_SHA", "0" * 40),
            ("REMOTE_TAG", self.revision),
        ):
            with self.subTest(field=field):
                proc = subprocess.run(
                    ["bash", script],
                    cwd=self.root,
                    env=env | {field: bad},
                    capture_output=True,
                    check=False,
                )
                self.assertNotEqual(proc.returncode, 0)
                self.assertFalse(call.exists())
        subprocess.run(["bash", script], cwd=self.root, env=env, check=True)
        args = call.read_text().splitlines()
        self.assertEqual(args[:3], ["release", "create", TAG])
        self.assertIn("--verify-tag", args)
        self.assertNotIn("--clobber", args)
        self.assertTrue(all(str(p) in args for p in self.out.iterdir()))
