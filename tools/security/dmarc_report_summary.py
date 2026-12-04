#!/usr/bin/env python3
"""Read-only summary of the DMARC aggregate reports SES received for the mail domain (AA-1185, S304).

Receivers send aggregate reports (RFC 7489 appendix C XML, zipped or gzipped, attached to a mail) to the `rua` address
of _dmarc.<zone>. SES stores each mail as one S3 object (accounts/aa365/dmarc_reports.tf, prefix aggregate/, expiry 30
days). This tool reads those objects and prints, per sending source (IP + header From domain), how many messages
passed or failed DMARC, DKIM-aligned and SPF-aligned, so the tech lead can see which senders are not aligned before
the policy moves from p=none to quarantine. Stdlib only; S3 through the `aws` CLI (read-only: one `s3 cp --recursive`
into a temporary folder that is deleted afterwards).

  python3 tools/security/dmarc_report_summary.py --profile aa365-admin --region us-west-1
      bucket = <name prefix>-dmarc-reports-<account id of the profile> (the Terraform name), prefix aggregate/
  python3 tools/security/dmarc_report_summary.py --bucket NAME --prefix aggregate/ --profile aa365-admin
  python3 tools/security/dmarc_report_summary.py --dir FOLDER        local files: SES mail objects (.eml or no
                                                                    extension), .xml, .xml.gz / .gz, .zip
Options: --since-days N (only reports whose period ends in the last N days), --json (machine output),
         --fail-on-fail (exit 1 when any message failed DMARC), --max-report-bytes (decompressed size cap per report).

Untrusted input: the mails come from anyone who knows the address. A report is parsed only if it has no DOCTYPE or
ENTITY declaration (no entity expansion) and decompresses to at most --max-report-bytes; anything else is counted as
skipped with a reason, never fatal.

Exit: 0 done | 1 --fail-on-fail and at least one DMARC fail | 2 bad input or the aws CLI failed.
"""
from __future__ import annotations

import argparse
import datetime as dt
import email
import email.policy
import gzip
import io
import json
import os
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
import zipfile
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable, Iterable

DEFAULT_PREFIX = "aggregate/"
DEFAULT_NAME_PREFIX = "aa-cis-dev"
DEFAULT_MAX_REPORT_BYTES = 20 * 1024 * 1024
SETUP_NOTIFICATION = "AMAZON_SES_SETUP_NOTIFICATION"

GZIP_MAGIC = b"\x1f\x8b"
ZIP_MAGIC = b"PK\x03\x04"


class ReportError(ValueError):
    """A report that is not parsed (reason in the message)."""


@dataclass
class Report:
    org_name: str
    report_id: str
    begin: int
    end: int
    policy_domain: str
    policy_p: str
    records: list[dict] = field(default_factory=list)


@dataclass
class SourceRow:
    source_ip: str
    header_from: str
    messages: int = 0
    dmarc_pass: int = 0
    dmarc_fail: int = 0
    dkim_aligned_pass: int = 0
    spf_aligned_pass: int = 0
    dispositions: dict[str, int] = field(default_factory=dict)
    reporters: set[str] = field(default_factory=set)


# ── report payloads ──────────────────────────────────────────────────────────────────────────────


def _bounded_read(stream: io.BufferedIOBase, limit: int) -> bytes:
    data = stream.read(limit + 1)
    if len(data) > limit:
        raise ReportError(f"report larger than {limit} bytes once decompressed")
    return data


def payload_to_xml(data: bytes, name: str = "", limit: int = DEFAULT_MAX_REPORT_BYTES) -> list[bytes]:
    """Return the XML documents held in one attachment or file (gzip, zip or plain XML)."""
    if data.startswith(GZIP_MAGIC):
        with gzip.GzipFile(fileobj=io.BytesIO(data)) as gz:
            return [_bounded_read(gz, limit)]
    if data.startswith(ZIP_MAGIC):
        out = []
        with zipfile.ZipFile(io.BytesIO(data)) as zf:
            for info in zf.infolist():
                if info.is_dir() or not info.filename.lower().endswith(".xml"):
                    continue
                if info.file_size > limit:
                    raise ReportError(f"report larger than {limit} bytes once decompressed")
                with zf.open(info) as member:
                    out.append(_bounded_read(member, limit))
        return out
    head = data.lstrip()[:64].lower()
    if head.startswith(b"<?xml") or head.startswith(b"<feedback") or name.lower().endswith(".xml"):
        if len(data) > limit:
            raise ReportError(f"report larger than {limit} bytes")
        return [data]
    return []


def _local(tag: str) -> str:
    return tag.rsplit("}", 1)[-1]


def _child(el: ET.Element | None, name: str) -> ET.Element | None:
    if el is None:
        return None
    for c in el:
        if _local(c.tag) == name:
            return c
    return None


def _children(el: ET.Element | None, name: str) -> list[ET.Element]:
    if el is None:
        return []
    return [c for c in el if _local(c.tag) == name]


def _text(el: ET.Element | None, *path: str) -> str:
    for name in path:
        el = _child(el, name)
    return (el.text or "").strip() if el is not None else ""


def _int(value: str, default: int = 0) -> int:
    try:
        return int(value)
    except (TypeError, ValueError):
        return default


def parse_report(xml_bytes: bytes) -> Report:
    """Parse one aggregate report (RFC 7489 appendix C; DMARCbis namespaces accepted)."""
    probe = xml_bytes[:4096].upper()
    if b"<!DOCTYPE" in probe or b"<!ENTITY" in xml_bytes.upper():
        raise ReportError("DOCTYPE or ENTITY declaration refused")
    try:
        root = ET.fromstring(xml_bytes)
    except ET.ParseError as exc:
        raise ReportError(f"not well-formed XML ({exc})") from None
    if _local(root.tag) != "feedback":
        raise ReportError(f"root element is <{_local(root.tag)}>, not <feedback>")
    meta = _child(root, "report_metadata")
    policy = _child(root, "policy_published")
    report = Report(
        org_name=_text(meta, "org_name") or "(unknown reporter)",
        report_id=_text(meta, "report_id"),
        begin=_int(_text(meta, "date_range", "begin")),
        end=_int(_text(meta, "date_range", "end")),
        policy_domain=_text(policy, "domain"),
        policy_p=_text(policy, "p"),
    )
    for rec in _children(root, "record"):
        row = _child(rec, "row")
        evaluated = _child(row, "policy_evaluated")
        report.records.append(
            {
                "source_ip": _text(row, "source_ip"),
                "count": _int(_text(row, "count")),
                "disposition": _text(evaluated, "disposition") or "none",
                "dkim": _text(evaluated, "dkim").lower(),
                "spf": _text(evaluated, "spf").lower(),
                "header_from": _text(rec, "identifiers", "header_from").lower(),
            }
        )
    return report


# ── mails and files ──────────────────────────────────────────────────────────────────────────────


def reports_from_bytes(data: bytes, name: str, limit: int) -> tuple[list[Report], list[str]]:
    """Reports in one stored object (a raw report file or a whole mail), and skip reasons."""
    reports: list[Report] = []
    skipped: list[str] = []

    def take(payload: bytes, label: str) -> None:
        try:
            for doc in payload_to_xml(payload, label, limit):
                reports.append(parse_report(doc))
        except (ReportError, OSError, EOFError, zipfile.BadZipFile) as exc:
            skipped.append(f"{name}: {label or 'payload'}: {exc}")

    if Path(name).name == SETUP_NOTIFICATION:
        return reports, skipped
    head = data.lstrip()[:16].lower()
    if data.startswith((GZIP_MAGIC, ZIP_MAGIC)) or head.startswith((b"<?xml", b"<feedback")):
        take(data, name)
        return reports, skipped

    msg = email.message_from_bytes(data, policy=email.policy.default)
    found = False
    for part in msg.walk():
        if part.is_multipart():
            continue
        filename = part.get_filename() or ""
        ctype = part.get_content_type()
        looks_like_report = filename.lower().endswith((".xml", ".gz", ".gzip", ".zip")) or ctype in {
            "application/gzip",
            "application/x-gzip",
            "application/zip",
            "application/x-zip-compressed",
            "application/xml",
            "text/xml",
        }
        if not looks_like_report:
            continue
        payload = part.get_payload(decode=True) or b""
        found = True
        take(payload, filename or ctype)
    if not found:
        skipped.append(f"{name}: no report attachment")
    return reports, skipped


def iter_files(folder: Path) -> Iterable[Path]:
    for path in sorted(folder.rglob("*")):
        if path.is_file():
            yield path


def load_folder(folder: Path, limit: int) -> tuple[list[Report], list[str]]:
    reports: list[Report] = []
    skipped: list[str] = []
    for path in iter_files(folder):
        got, skip = reports_from_bytes(path.read_bytes(), str(path.relative_to(folder)), limit)
        reports.extend(got)
        skipped.extend(skip)
    return reports, skipped


# ── summary ──────────────────────────────────────────────────────────────────────────────────────


def dedupe(reports: list[Report]) -> list[Report]:
    """A reporter may send the same report twice (retries); keep one per (reporter, report id)."""
    seen: set[tuple[str, str]] = set()
    out = []
    for r in reports:
        key = (r.org_name, r.report_id)
        if r.report_id and key in seen:
            continue
        seen.add(key)
        out.append(r)
    return out


def summarize(reports: list[Report], since: int | None = None) -> dict:
    rows: dict[tuple[str, str], SourceRow] = {}
    used = [r for r in dedupe(reports) if since is None or r.end >= since]
    for rep in used:
        for rec in rep.records:
            key = (rec["source_ip"], rec["header_from"])
            row = rows.setdefault(key, SourceRow(source_ip=key[0], header_from=key[1]))
            n = rec["count"]
            row.messages += n
            dkim_ok = rec["dkim"] == "pass"
            spf_ok = rec["spf"] == "pass"
            row.dkim_aligned_pass += n if dkim_ok else 0
            row.spf_aligned_pass += n if spf_ok else 0
            if dkim_ok or spf_ok:
                row.dmarc_pass += n
            else:
                row.dmarc_fail += n
            row.dispositions[rec["disposition"]] = row.dispositions.get(rec["disposition"], 0) + n
            row.reporters.add(rep.org_name)
    ordered = sorted(rows.values(), key=lambda r: (-r.dmarc_fail, -r.messages, r.source_ip, r.header_from))
    return {
        "reports": len(used),
        "reporters": sorted({r.org_name for r in used}),
        "period": {
            "begin": min((r.begin for r in used), default=0),
            "end": max((r.end for r in used), default=0),
        },
        "policy": sorted({f"{r.policy_domain} p={r.policy_p}" for r in used if r.policy_domain}),
        "messages": sum(r.messages for r in ordered),
        "dmarc_fail": sum(r.dmarc_fail for r in ordered),
        "sources": [
            {
                "source_ip": r.source_ip,
                "header_from": r.header_from,
                "messages": r.messages,
                "dmarc_pass": r.dmarc_pass,
                "dmarc_fail": r.dmarc_fail,
                "dkim_aligned_pass": r.dkim_aligned_pass,
                "spf_aligned_pass": r.spf_aligned_pass,
                "dispositions": dict(sorted(r.dispositions.items())),
                "reporters": sorted(r.reporters),
            }
            for r in ordered
        ],
    }


def _day(ts: int) -> str:
    if not ts:
        return "-"
    return dt.datetime.fromtimestamp(ts, tz=dt.timezone.utc).strftime("%Y-%m-%d")


def render_text(summary: dict, skipped: list[str]) -> str:
    lines = [
        f"DMARC aggregate reports: {summary['reports']} report(s) from {len(summary['reporters'])} reporter(s), "
        f"{_day(summary['period']['begin'])} .. {_day(summary['period']['end'])} (UTC)",
        f"Policy published: {', '.join(summary['policy']) or '-'}",
        f"Messages: {summary['messages']}, DMARC fail: {summary['dmarc_fail']}",
        "",
    ]
    header = ("source_ip", "header_from", "msgs", "pass", "FAIL", "dkim_ok", "spf_ok", "disposition", "reporters")
    table = [header] + [
        (
            s["source_ip"],
            s["header_from"],
            str(s["messages"]),
            str(s["dmarc_pass"]),
            str(s["dmarc_fail"]),
            str(s["dkim_aligned_pass"]),
            str(s["spf_aligned_pass"]),
            ",".join(f"{k}:{v}" for k, v in s["dispositions"].items()),
            ",".join(s["reporters"]),
        )
        for s in summary["sources"]
    ]
    widths = [max(len(row[i]) for row in table) for i in range(len(header))]
    for row in table:
        lines.append("  ".join(cell.ljust(widths[i]) for i, cell in enumerate(row)).rstrip())
    if not summary["sources"]:
        lines.append("(no records)")
    if skipped:
        lines += ["", f"Skipped {len(skipped)} object(s) or attachment(s):"] + [f"  {s}" for s in skipped]
    return "\n".join(lines) + "\n"


# ── S3 ───────────────────────────────────────────────────────────────────────────────────────────

Runner = Callable[[list[str]], subprocess.CompletedProcess]


def _run(cmd: list[str]) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True, check=False)


def _aws(args: list[str], profile: str | None, region: str | None) -> list[str]:
    cmd = ["aws", *args]
    if profile:
        cmd += ["--profile", profile]
    if region:
        cmd += ["--region", region]
    return cmd


def resolve_bucket(bucket: str | None, name_prefix: str, profile: str | None, region: str | None, run: Runner) -> str:
    if bucket:
        return bucket
    res = run(_aws(["sts", "get-caller-identity", "--query", "Account", "--output", "text"], profile, region))
    account = (res.stdout or "").strip()
    if res.returncode != 0 or not account.isdigit():
        raise RuntimeError("aws sts get-caller-identity failed; pass --bucket or sign in to the profile first")
    return f"{name_prefix}-dmarc-reports-{account}"


def download(bucket: str, prefix: str, dest: Path, profile: str | None, region: str | None, run: Runner) -> None:
    res = run(_aws(["s3", "cp", f"s3://{bucket}/{prefix}", str(dest), "--recursive", "--only-show-errors"], profile, region))
    if res.returncode != 0:
        raise RuntimeError(f"aws s3 cp failed: {(res.stderr or '').strip()[:300]}")


# ── CLI ──────────────────────────────────────────────────────────────────────────────────────────


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n", 1)[0])
    src = p.add_mutually_exclusive_group()
    src.add_argument("--dir", type=Path, help="read local files instead of S3")
    src.add_argument("--bucket", help="S3 bucket (default: <name prefix>-dmarc-reports-<account id>)")
    p.add_argument("--prefix", default=DEFAULT_PREFIX)
    p.add_argument("--name-prefix", default=DEFAULT_NAME_PREFIX)
    p.add_argument("--profile", default=os.environ.get("AWS_PROFILE"))
    p.add_argument("--region", default=os.environ.get("AWS_REGION", "us-west-1"))
    p.add_argument("--since-days", type=int, default=None)
    p.add_argument("--json", action="store_true")
    p.add_argument("--fail-on-fail", action="store_true")
    p.add_argument("--max-report-bytes", type=int, default=DEFAULT_MAX_REPORT_BYTES)
    return p


def main(argv: list[str] | None = None, run: Runner = _run, now: dt.datetime | None = None) -> int:
    args = build_parser().parse_args(argv)
    if args.max_report_bytes < 1 or (args.since_days is not None and args.since_days < 1):
        print("--max-report-bytes and --since-days must be positive", file=sys.stderr)
        return 2
    since = None
    if args.since_days is not None:
        now = now or dt.datetime.now(tz=dt.timezone.utc)
        since = int((now - dt.timedelta(days=args.since_days)).timestamp())
    try:
        if args.dir:
            if not args.dir.is_dir():
                print(f"not a folder: {args.dir}", file=sys.stderr)
                return 2
            reports, skipped = load_folder(args.dir, args.max_report_bytes)
        else:
            bucket = resolve_bucket(args.bucket, args.name_prefix, args.profile, args.region, run)
            with tempfile.TemporaryDirectory(prefix="dmarc-reports-") as tmp:
                download(bucket, args.prefix, Path(tmp), args.profile, args.region, run)
                reports, skipped = load_folder(Path(tmp), args.max_report_bytes)
    except RuntimeError as exc:
        print(str(exc), file=sys.stderr)
        return 2
    summary = summarize(reports, since)
    if args.json:
        print(json.dumps({**summary, "skipped": skipped}, indent=2, sort_keys=True))
    else:
        sys.stdout.write(render_text(summary, skipped))
    return 1 if args.fail_on_fail and summary["dmarc_fail"] else 0


if __name__ == "__main__":
    sys.exit(main())
