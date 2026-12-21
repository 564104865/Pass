#!/usr/bin/env python3
"""Privacy and accidental-artifact guardrail for git-tracked files."""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable


HOME_PREFIX = "/" + "Users" + "/"
PEM_BEGIN = "-----BEGIN "
PEM_PRIVATE_KEY = (
    re.compile(
        re.escape(PEM_BEGIN)
        + r"(?:[A-Z0-9 ]*)PRIVATE"
        + r" KEY-----|"
        + re.escape(PEM_BEGIN)
        + r"PGP PRIVATE"
        + r" KEY BLOCK-----"
    )
)
HOME_PATH_RE = re.compile(
    re.escape(HOME_PREFIX) + r"(?!\.{1,2}(?:/|\s|$))[^/\s\"'<>]+/"
)
BUNDLE_ID_RE = re.compile(
    r"\bcom\." + r"[A-Za-z0-9_-]+" + r"\.pass(?:\.[A-Za-z0-9_-]+)?\b"
)
EMAIL_RE = re.compile(
    r"(?<![A-Za-z0-9._%+-])"
    r"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+"
    r"(?![A-Za-z0-9.-])"
)
TOKEN_PATTERNS = (
    (
        "github-token",
        re.compile(
            r"(?:gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{20,})"
        ),
    ),
    (
        "cloud-access-key",
        re.compile(r"(?:AKIA|ASIA)[A-Z0-9]{16}"),
    ),
    (
        "api-secret-token",
        re.compile(r"(?:sk|rk)[-_](?:(?:live|test)[-_])?[A-Za-z0-9_-]{20,}"),
    ),
    (
        "slack-token",
        re.compile(r"xox[baprs]-[0-9A-Za-z-]{10,}"),
    ),
    (
        "google-api-key",
        re.compile(r"AIza[0-9A-Za-z_-]{35}"),
    ),
    (
        "jwt-token",
        re.compile(
            r"eyJ[A-Za-z0-9_-]{8,}\."
            r"eyJ[A-Za-z0-9_-]{8,}\."
            r"[A-Za-z0-9_-]{8,}"
        ),
    ),
    (
        "bearer-token",
        re.compile(
            r"(?i)\bBearer[ \t]+[A-Za-z0-9._~+/-]{24,}=*(?![A-Za-z0-9._~+/-])"
        ),
    ),
)

FORBIDDEN_EXTENSIONS = {
    ".log",
    ".jsonl",
    ".trace",
    ".har",
    ".sqlite",
    ".sqlite3",
    ".sqlite-wal",
    ".sqlite-shm",
    ".db",
    ".pem",
    ".key",
    ".p12",
    ".pfx",
    ".mobileprovision",
}
FORBIDDEN_SEGMENTS = {
    ".omo",
    ".build",
    ".swiftpm",
    "logs",
    "summaries",
    "transcripts",
    "dumps",
}
SUMMARY_STEMS = {
    "summary",
    "handoff-summary",
    "session-summary",
    "transcript",
    "session-log",
    "debug-log",
    "dump",
}
ALLOWED_BINARY_ASSET_RE = re.compile(
    r"^Assets/(?:Pass\.iconset/)?[A-Za-z0-9_@.-]+\.(?:png|icns)$"
)
SAFE_EMAIL_DOMAINS = {
    "example.com",
    "example.net",
    "example.org",
    "users.noreply.github.com",
}
SAFE_EMAIL_SUFFIXES = (".example", ".invalid", ".test")


@dataclass(frozen=True)
class Finding:
    rule: str
    path: str
    line: int | None
    message: str

    def render(self) -> str:
        location = self.path if self.line is None else f"{self.path}:{self.line}"
        return f"{location}: [{self.rule}] {self.message}"


def _is_safe_email(value: str) -> bool:
    domain = value.rsplit("@", 1)[1].lower().rstrip(".")
    return domain in SAFE_EMAIL_DOMAINS or domain.endswith(SAFE_EMAIL_SUFFIXES)


def _is_forbidden_artifact(relative_path: str) -> str | None:
    path = Path(relative_path)
    parts = path.parts
    lower_parts = tuple(part.lower() for part in parts)
    lower_name = path.name.lower()

    if lower_name == ".ds_store" or lower_name == ".env" or lower_name.startswith(
        ".env."
    ):
        return "hidden environment or Finder artifact"
    if lower_name.endswith(".dsym") or lower_name.endswith(".xcarchive"):
        return "build or debug artifact"
    if path.suffix.lower() in FORBIDDEN_EXTENSIONS:
        return "log, database, or credential artifact"
    if "logs" in lower_parts or "summaries" in lower_parts:
        return "log or summary directory"
    if any(part in FORBIDDEN_SEGMENTS for part in lower_parts):
        return "ignored agent or build artifact"
    if (
        lower_name.endswith(".app")
        or "dumps" in lower_parts
        or "transcripts" in lower_parts
    ):
        return "bundle, dump, or transcript artifact"
    if path.stem.lower() in SUMMARY_STEMS or lower_name.endswith(
        (".summary", ".transcript")
    ):
        return "summary or transcript artifact"
    return None


def _scan_text(
    relative_path: str, text: str, *, include_artifact_checks: bool = True
) -> list[Finding]:
    findings: list[Finding] = []
    if include_artifact_checks:
        artifact_reason = _is_forbidden_artifact(relative_path)
        if artifact_reason:
            findings.append(
                Finding(
                    "forbidden-artifact",
                    relative_path,
                    None,
                    artifact_reason,
                )
            )

    for line_number, line in enumerate(text.splitlines(), start=1):
        if HOME_PATH_RE.search(line):
            findings.append(
                Finding(
                    "absolute-user-path",
                    relative_path,
                    line_number,
                    "absolute macOS user home path",
                )
            )
        if BUNDLE_ID_RE.search(line):
            findings.append(
                Finding(
                    "personal-bundle-id",
                    relative_path,
                    line_number,
                    "personal com.<user>.pass identifier",
                )
            )
        if PEM_PRIVATE_KEY.search(line):
            findings.append(
                Finding(
                    "private-key",
                    relative_path,
                    line_number,
                    "private key material",
                )
            )
        for rule, pattern in TOKEN_PATTERNS:
            if pattern.search(line):
                findings.append(
                    Finding(rule, relative_path, line_number, "credential token")
                )
        for match in EMAIL_RE.finditer(line):
            if not _is_safe_email(match.group(0)):
                findings.append(
                    Finding(
                        "real-email",
                        relative_path,
                        line_number,
                        "non-placeholder email address",
                    )
                )
    return findings


def scan_content(relative_path: str, data: bytes) -> list[Finding]:
    """Scan one file's bytes. Output never includes matched sensitive values."""
    is_binary = b"\x00" in data[:8192]
    if not is_binary:
        try:
            text = data.decode("utf-8")
        except UnicodeDecodeError:
            is_binary = True
        else:
            return _scan_text(relative_path, text)

    if not ALLOWED_BINARY_ASSET_RE.fullmatch(relative_path):
        return [
            Finding(
                "unexpected-binary",
                relative_path,
                None,
                "binary file outside approved Assets image paths",
            )
        ]
    # Approved assets may still leak text in metadata or appended payloads.
    return _scan_text(
        relative_path,
        data.decode("latin-1"),
        include_artifact_checks=False,
    )


def tracked_files(root: Path) -> list[str]:
    result = subprocess.run(
        ["git", "-C", str(root), "ls-files", "-z", "--cached"],
        check=False,
        capture_output=True,
    )
    if result.returncode != 0:
        message = result.stderr.decode("utf-8", errors="replace").strip()
        raise RuntimeError(message or "git ls-files failed")
    return [
        item.decode("utf-8", errors="surrogateescape")
        for item in result.stdout.split(b"\x00")
        if item
    ]


def scan_repository(root: Path) -> list[Finding]:
    root = root.resolve()
    findings: list[Finding] = []
    for relative_path in tracked_files(root):
        path = root / relative_path
        if path.is_symlink():
            target = str(path.readlink())
            findings.extend(_scan_text(relative_path, target))
            continue
        if not path.is_file():
            findings.append(
                Finding(
                    "missing-tracked-file",
                    relative_path,
                    None,
                    "tracked path is absent from the working tree",
                )
            )
            continue
        findings.extend(scan_content(relative_path, path.read_bytes()))
    return findings


def render_findings(findings: Iterable[Finding]) -> str:
    return "\n".join(finding.render() for finding in findings)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--root",
        type=Path,
        default=Path("."),
        help="git repository root (default: current directory)",
    )
    args = parser.parse_args(argv)

    try:
        findings = scan_repository(args.root)
    except (OSError, RuntimeError) as error:
        print(f"privacy-check: {error}", file=sys.stderr)
        return 2

    if findings:
        print(render_findings(findings))
        print(f"privacy-check: {len(findings)} finding(s)", file=sys.stderr)
        return 1
    print("privacy-check: clean")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
