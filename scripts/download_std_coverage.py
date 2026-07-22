#!/usr/bin/env python3
"""Download std coverage reports from CodeArts Artifact.

Default behavior:
  - query DevRepo for coverage_report_for_std_main.tar.gz
  - pick the newest build version
  - download it into the current directory

Authentication:
  - use TOKEN as an existing X-Auth-Token, or
  - use HUAWEICLOUD_USERNAME / HUAWEICLOUD_DOMAIN / HUAWEICLOUD_PASSWORD, or
  - prompt for missing IAM fields.
"""

from __future__ import annotations

import argparse
import getpass
import json
import os
import re
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import requests
import urllib3


PROJECT_ID = "44e9333d2f2d4b25802e4a62beb611b2"
REGION = "cn-north-4"
PROJECT_NAME = "cn-north-4"
DEFAULT_REPORT_ROOT = "coverage_report_for_std_main"
DEFAULT_REPORT_FILE = "coverage_report_for_std_main.tar.gz"

TOKEN_ENV = "TOKEN"
TIMEOUT = 30.0

IAM_TOKEN_URL = "https://iam.myhuaweicloud.com/v3/auth/tokens?nocatalog=true"
DEVREPO_API_BASE = f"https://cloudartifacts-ext.{REGION}.myhuaweicloud.com"
VERSION_RE = re.compile(r"/(20\d{6}(?:\.\d+)?)/")


urllib3.disable_warnings(urllib3.exceptions.InsecureRequestWarning)


@dataclass(frozen=True)
class ArtifactEntry:
    name: str
    path: str
    modified_time: str
    size: int
    download_url: str
    version: str

    @classmethod
    def from_node(cls, node: dict[str, Any]) -> "ArtifactEntry":
        path = str(node.get("path") or node.get("repo_file_path") or "")
        match = VERSION_RE.search(path)
        return cls(
            name=str(node.get("name") or ""),
            path=path,
            modified_time=str(node.get("modified_time") or ""),
            size=int(node.get("size") or 0),
            download_url=str(node.get("download_url") or ""),
            version=match.group(1) if match else "",
        )


def die(message: str, code: int = 1) -> None:
    print(f"[ERR] {message}", file=sys.stderr)
    raise SystemExit(code)


def format_size(size: int) -> str:
    if size <= 0:
        return "-"
    value = float(size)
    for unit in ("B", "KB", "MB", "GB"):
        if value < 1024 or unit == "GB":
            return f"{value:.2f} {unit}" if unit != "B" else f"{int(value)} B"
        value /= 1024
    return f"{size} B"


def version_key(version: str) -> tuple[int, int]:
    if not version:
        return (0, -1)
    head, _, tail = version.partition(".")
    try:
        date = int(head)
    except ValueError:
        date = 0
    try:
        sub = int(tail) if tail else 0
    except ValueError:
        sub = -1
    return (date, sub)


def get_iam_token(args: argparse.Namespace) -> str:
    token = args.token or os.environ.get(TOKEN_ENV, "")
    if token:
        return token

    username = args.username or os.environ.get("HUAWEICLOUD_USERNAME", "")
    domain = args.domain or os.environ.get("HUAWEICLOUD_DOMAIN", "")
    password = args.password or os.environ.get("HUAWEICLOUD_PASSWORD", "")

    if not username:
        username = input("IAM username: ").strip()
    if not domain:
        domain = input("Tenant/domain name: ").strip()
    if not password:
        password = getpass.getpass("IAM password: ")

    if not (username and domain and password):
        die("missing IAM username/domain/password")

    payload = {
        "auth": {
            "identity": {
                "methods": ["password"],
                "password": {
                    "user": {
                        "name": username,
                        "password": password,
                        "domain": {"name": domain},
                    }
                },
            },
            "scope": {"project": {"name": PROJECT_NAME}},
        }
    }
    resp = requests.post(
        IAM_TOKEN_URL,
        headers={"Content-Type": "application/json"},
        json=payload,
        timeout=TIMEOUT,
        verify=False,
    )
    if resp.status_code >= 400:
        die(f"IAM token request failed: HTTP {resp.status_code} {resp.text[:300]}")

    token = resp.headers.get("X-Subject-Token", "")
    if not token:
        die("IAM response did not contain X-Subject-Token")
    return token


def make_session(token: str) -> requests.Session:
    session = requests.Session()
    session.headers.update(
        {
            "X-Auth-Token": token,
            "Content-Type": "application/json",
            "User-Agent": "download-std-coverage/1.0",
        }
    )
    return session


def query_entries(
    session: requests.Session,
    report_file: str,
    report_root: str,
    page_size: int = 100,
) -> list[ArtifactEntry]:
    url = f"{DEVREPO_API_BASE}/devreposerver/v5/files/list"
    page_no = 1
    entries: list[ArtifactEntry] = []

    while True:
        payload = {
            "page_size": page_size,
            "page_no": page_no,
            "search_name": report_file,
            "project_id": PROJECT_ID,
        }
        resp = session.post(url, data=json.dumps(payload), timeout=TIMEOUT, verify=False)
        if resp.status_code >= 400:
            die(f"DevRepo query failed: HTTP {resp.status_code} {resp.text[:300]}")

        data = resp.json()
        if data.get("status") != "success":
            die(f"DevRepo query failed: {data}")

        result = data.get("result") or {}
        for node in result.get("data") or []:
            if node.get("type") != "file":
                continue
            entry = ArtifactEntry.from_node(node)
            if entry.name != report_file:
                continue
            if not entry.path.startswith(f"/{report_root}/"):
                continue
            if not entry.download_url:
                continue
            entries.append(entry)

        total_pages = int(result.get("total_pages") or 1)
        if page_no >= total_pages:
            break
        page_no += 1

    return sorted(
        entries,
        key=lambda e: (version_key(e.version), e.modified_time, e.path),
        reverse=True,
    )


def display_path(entry: ArtifactEntry, full_path: bool) -> str:
    path = f"{entry.path}{entry.name}"
    if full_path:
        return path
    prefix = f"/{DEFAULT_REPORT_ROOT}/"
    if path.startswith(prefix):
        return path[len(prefix) :]
    return path.lstrip("/")


def print_entries(entries: list[ArtifactEntry], limit: int, full_path: bool) -> None:
    if not entries:
        print("[INFO] no matching artifacts")
        return

    selected = entries if limit <= 0 else entries[:limit]
    rows = []
    for entry in selected:
        row = [
            entry.modified_time or "-",
            format_size(entry.size),
        ]
        if full_path:
            row.append(display_path(entry, full_path))
        rows.append(tuple(row))

    headers = ("MODIFIED", "SIZE", "PATH") if full_path else ("MODIFIED", "SIZE")
    widths = [
        max(len(headers[idx]), *(len(row[idx]) for row in rows))
        for idx in range(len(headers))
    ]

    print(
        f"{headers[0]:<{widths[0]}}  "
        f"{headers[1]:>{widths[1]}}"
        + (f"  {headers[2]}" if full_path else "")
    )
    print(
        f"{'-' * widths[0]}  "
        f"{'-' * widths[1]}"
        + (f"  {'-' * widths[2]}" if full_path else "")
    )
    for row in rows:
        modified, size = row[0], row[1]
        print(
            f"{modified:<{widths[0]}}  "
            f"{size:>{widths[1]}}"
            + (f"  {row[2]}" if full_path else "")
        )


def pick_entry(entries: list[ArtifactEntry], version: str | None) -> ArtifactEntry:
    if not entries:
        die("no matching coverage report artifacts found")

    if version:
        for entry in entries:
            if entry.version == version:
                return entry
        die(f"version not found: {version}")

    return entries[0]


def output_path(outdir: Path, entry: ArtifactEntry, overwrite: bool) -> Path:
    outdir.mkdir(parents=True, exist_ok=True)
    target = outdir / entry.name
    if overwrite or not target.exists():
        return target

    stem = target.name
    suffix = ""
    if "." in target.name:
        # Preserve compound archive suffixes such as .tar.gz.
        for compound in (".tar.gz", ".tar.xz", ".tar.bz2"):
            if target.name.endswith(compound):
                stem = target.name[: -len(compound)]
                suffix = compound
                break
        else:
            stem = target.stem
            suffix = target.suffix

    index = 1
    while True:
        candidate = outdir / f"{stem} ({index}){suffix}"
        if not candidate.exists():
            return candidate
        index += 1


def download(entry: ArtifactEntry, session: requests.Session, outdir: Path, overwrite: bool) -> Path:
    target = output_path(outdir, entry, overwrite)
    print(f"[INFO] version: {entry.version}")
    print(f"[INFO] url: {entry.download_url}")
    print(f"[INFO] output: {target}")

    with session.get(entry.download_url, stream=True, timeout=TIMEOUT, verify=False) as resp:
        if resp.status_code >= 400:
            die(f"download failed: HTTP {resp.status_code} {resp.text[:300]}")
        total = int(resp.headers.get("Content-Length") or entry.size or 0)
        downloaded = 0
        target.parent.mkdir(parents=True, exist_ok=True)
        with target.open("wb") as fp:
            for chunk in resp.iter_content(chunk_size=1024 * 1024):
                if not chunk:
                    continue
                fp.write(chunk)
                downloaded += len(chunk)
                if total > 0:
                    percent = min(downloaded / total * 100, 100)
                    print(
                        f"\r[INFO] downloaded {downloaded / 1024 / 1024:.1f}/"
                        f"{total / 1024 / 1024:.1f} MB ({percent:.1f}%)",
                        end="",
                    )
                else:
                    print(
                        f"\r[INFO] downloaded {downloaded / 1024 / 1024:.1f} MB",
                        end="",
                    )
        print()

    print(f"[OK] downloaded: {target}")
    md5 = resp.headers.get("md5")
    sha256 = resp.headers.get("sha256")
    if md5:
        print(f"[INFO] md5: {md5}")
    if sha256:
        print(f"[INFO] sha256: {sha256}")
    return target


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Query or download the latest std coverage report artifact."
    )
    parser.add_argument("--query", action="store_true", help="list matching versions only")
    parser.add_argument("--download", action="store_true", help="download after querying")
    parser.add_argument("--version", help="build version to download, for example 20260525.1")
    parser.add_argument("--limit", type=int, default=20, help="query output limit; <=0 means all")
    parser.add_argument(
        "-o",
        "--outdir",
        default=".",
        help="download directory, default: current directory",
    )
    parser.add_argument("--overwrite", action="store_true", help="overwrite existing file")
    parser.add_argument(
        "--allow-missing",
        action="store_true",
        help="exit successfully when no matching artifacts are found",
    )
    parser.add_argument(
        "--full-path",
        action="store_true",
        help="show full Artifact paths in query output",
    )
    parser.add_argument("--report-root", default=DEFAULT_REPORT_ROOT)
    parser.add_argument("--report-file", default=DEFAULT_REPORT_FILE)
    parser.add_argument("--token", help="existing X-Auth-Token; defaults to TOKEN env")
    parser.add_argument("--username", help="IAM username; defaults to HUAWEICLOUD_USERNAME")
    parser.add_argument("--domain", help="IAM tenant/domain; defaults to HUAWEICLOUD_DOMAIN")
    parser.add_argument(
        "--password",
        help="IAM password; prefer HUAWEICLOUD_PASSWORD or interactive prompt",
    )
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    token = get_iam_token(args)
    session = make_session(token)
    entries = query_entries(session, args.report_file, args.report_root)

    if args.query:
        print_entries(entries, args.limit, args.full_path)
        if not args.download:
            return

    if not entries and args.allow_missing:
        print("[WARN] no matching coverage report artifacts found", file=sys.stderr)
        return

    entry = pick_entry(entries, args.version)
    download(entry, session, Path(args.outdir).expanduser().resolve(), args.overwrite)


if __name__ == "__main__":
    main()
