#!/usr/bin/env python3
"""Tests for scripts/privacy-check.py using only synthetic data."""

from __future__ import annotations

import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[1]
SCRIPT_PATH = REPO_ROOT / "scripts" / "privacy-check.py"


def _load_scanner():
    spec = importlib.util.spec_from_file_location("privacy_check", SCRIPT_PATH)
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load privacy checker")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


SCANNER = _load_scanner()


def _join(*parts: str) -> str:
    return "".join(parts)


class PrivacyCheckTests(unittest.TestCase):
    def setUp(self) -> None:
        self._temp = tempfile.TemporaryDirectory()
        self.addCleanup(self._temp.cleanup)
        self.root = Path(self._temp.name)
        subprocess.run(
            ["git", "init", "-q", str(self.root)],
            check=True,
            capture_output=True,
        )

    def _write(self, relative_path: str, content: str | bytes) -> None:
        path = self.root / relative_path
        path.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(content, str):
            path.write_text(content, encoding="utf-8")
        else:
            path.write_bytes(content)

    def _stage(self, *relative_paths: str) -> None:
        subprocess.run(
            ["git", "-C", str(self.root), "add", "--", *relative_paths],
            check=True,
            capture_output=True,
        )

    def test_clean_repository_passes(self) -> None:
        self._write("README.md", "Synthetic documentation\n")
        self._stage("README.md")

        self.assertEqual(SCANNER.scan_repository(self.root), [])

    def test_detects_absolute_home_path_without_echoing_value(self) -> None:
        sample_path = _join("/", "Users", "/", "sample-person", "/", "Documents")
        self._write("notes.txt", f"local file: {sample_path}\n")
        self._stage("notes.txt")

        findings = SCANNER.scan_repository(self.root)

        self.assertEqual(
            [(item.rule, item.path, item.line) for item in findings],
            [("absolute-user-path", "notes.txt", 1)],
        )
        self.assertNotIn("sample-person", SCANNER.render_findings(findings))

    def test_detects_personal_bundle_identifier(self) -> None:
        sample = _join("com", ".", "sample-person", ".", "pass")
        self._write("identifier.txt", f"{sample}\n")
        self._stage("identifier.txt")

        findings = SCANNER.scan_repository(self.root)

        self.assertEqual([item.rule for item in findings], ["personal-bundle-id"])
        self.assertNotIn("sample-person", SCANNER.render_findings(findings))

    def test_detects_private_keys_and_synthetic_tokens(self) -> None:
        samples = [
            _join("-----BEGIN ", "OPENSSH ", "PRIVATE ", "KEY-----"),
            _join("gh", "p_", "A" * 36),
            _join("AK", "IA", "B" * 16),
            _join("sk-", "proj-", "C" * 24),
            _join("xox", "b-", "D" * 16),
            _join("AI", "za", "E" * 35),
            _join("eyJ", "header12", ".", "eyJ", "payload1", ".", "signature1"),
            _join("Bearer ", "F" * 30),
        ]
        self._write("secrets.txt", "\n".join(samples) + "\n")
        self._stage("secrets.txt")

        findings = SCANNER.scan_repository(self.root)
        rules = {item.rule for item in findings}

        self.assertEqual(
            rules,
            {
                "private-key",
                "github-token",
                "cloud-access-key",
                "api-secret-token",
                "slack-token",
                "google-api-key",
                "jwt-token",
                "bearer-token",
            },
        )
        rendered = SCANNER.render_findings(findings)
        self.assertNotIn("A" * 36, rendered)
        self.assertNotIn("C" * 24, rendered)

    def test_detects_realistic_email_and_allows_reserved_placeholders(self) -> None:
        realistic = _join("person", "@", "synthetic-mail", ".", "org")
        placeholders = [
            _join("person", "@", "example", ".", "com"),
            _join("ci", "@", "runner", ".", "test"),
            _join("dev", "@", "service", ".", "invalid"),
        ]
        self._write("contacts.txt", realistic + "\n" + "\n".join(placeholders))
        self._stage("contacts.txt")

        findings = SCANNER.scan_repository(self.root)

        self.assertEqual([item.rule for item in findings], ["real-email"])
        self.assertNotIn(realistic, SCANNER.render_findings(findings))

    def test_rejects_logs_summaries_and_unapproved_binaries(self) -> None:
        self._write("debug.log", "synthetic line\n")
        self._write("summaries/session.md", "synthetic summary\n")
        self._write("summary.json", "{}\n")
        self._write("data/blob.bin", b"\x00\x01\x02")
        self._stage(
            "debug.log",
            "summaries/session.md",
            "summary.json",
            "data/blob.bin",
        )

        findings = SCANNER.scan_repository(self.root)

        self.assertTrue(
            {
                ("forbidden-artifact", "debug.log"),
                ("forbidden-artifact", "summaries/session.md"),
                ("forbidden-artifact", "summary.json"),
                ("unexpected-binary", "data/blob.bin"),
            }.issubset({(item.rule, item.path) for item in findings})
        )

    def test_allows_approved_asset_binary_but_scans_embedded_text(self) -> None:
        self._write("Assets/icon.png", b"\x89PNG\r\n\x1a\n\x00")
        self.assertEqual(
            SCANNER.scan_content("Assets/icon.png", b"\x89PNG\r\n\x1a\n\x00"),
            [],
        )

        leaked = _join("person", "@", "synthetic-mail", ".", "org").encode()
        findings = SCANNER.scan_content(
            "Assets/icon.png", b"\x89PNG\r\n\x1a\n\x00" + leaked
        )
        self.assertEqual([item.rule for item in findings], ["real-email"])

    def test_only_scans_git_tracked_files(self) -> None:
        sample = _join("com", ".", "sample-person", ".", "pass")
        self._write("untracked.txt", sample)
        self._write("tracked.txt", "safe\n")
        self._stage("tracked.txt")

        self.assertEqual(SCANNER.scan_repository(self.root), [])

        self._stage("untracked.txt")
        findings = SCANNER.scan_repository(self.root)
        self.assertEqual([item.path for item in findings], ["untracked.txt"])

    def test_cli_exit_status_and_redacted_output(self) -> None:
        sample = _join("com", ".", "sample-person", ".", "pass")
        self._write("tracked.txt", sample)
        self._stage("tracked.txt")

        result = subprocess.run(
            [sys.executable, str(SCRIPT_PATH), "--root", str(self.root)],
            check=False,
            capture_output=True,
            text=True,
        )

        self.assertEqual(result.returncode, 1)
        self.assertIn("personal-bundle-id", result.stdout)
        self.assertNotIn("sample-person", result.stdout + result.stderr)

    def test_scanner_and_test_sources_do_not_self_match(self) -> None:
        for path in (SCRIPT_PATH, Path(__file__).resolve()):
            with self.subTest(path=path.name):
                findings = SCANNER.scan_content(path.name, path.read_bytes())
                self.assertEqual(findings, [])


if __name__ == "__main__":
    unittest.main()
