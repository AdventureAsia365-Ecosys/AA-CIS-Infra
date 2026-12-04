"""AA-1185 (S304): offline tests of tools/security/dmarc_report_summary.py (no AWS, no network).

Reporter names, domains and IPs are invented (documentation ranges RFC 5737, the .test TLD). The aws CLI is injected.
Run: python3 -m pytest -p no:cacheprovider -q tools/security/tests/test_dmarc_report_summary.py
"""
from __future__ import annotations

import datetime as dt
import gzip
import io
import json
import subprocess
import sys
import zipfile
from email.message import EmailMessage
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tools" / "security"))

import dmarc_report_summary as tool  # noqa: E402

BEGIN = 1764720000  # 2025-12-03 00:00 UTC, a fixed value
END = BEGIN + 86399


def report_xml(org: str, report_id: str, records: list[tuple[str, int, str, str, str]], ns: str = "") -> bytes:
    rows = "".join(
        f"<record><row><source_ip>{ip}</source_ip><count>{n}</count><policy_evaluated>"
        f"<disposition>{disp}</disposition><dkim>{dkim}</dkim><spf>{spf}</spf></policy_evaluated></row>"
        f"<identifiers><header_from>example.test</header_from></identifiers></record>"
        for ip, n, disp, dkim, spf in records
    )
    xmlns = f' xmlns="{ns}"' if ns else ""
    return (
        f'<?xml version="1.0" encoding="UTF-8"?><feedback{xmlns}><report_metadata><org_name>{org}</org_name>'
        f"<email>reports@{org.lower().replace(' ', '-')}.test</email><report_id>{report_id}</report_id>"
        f"<date_range><begin>{BEGIN}</begin><end>{END}</end></date_range></report_metadata>"
        f"<policy_published><domain>example.test</domain><p>none</p></policy_published>{rows}</feedback>"
    ).encode()


def mail_with(attachment: bytes, filename: str, maintype: str, subtype: str) -> bytes:
    msg = EmailMessage()
    msg["From"] = "noreply@receiver-one.test"
    msg["To"] = "rua@dmarc.example.test"
    msg["Subject"] = "Report domain: example.test"
    msg.set_content("This is an aggregate report.")
    msg.add_attachment(attachment, maintype=maintype, subtype=subtype, filename=filename)
    return msg.as_bytes()


def gz(data: bytes) -> bytes:
    return gzip.compress(data, mtime=0)


def zipped(name: str, data: bytes) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as zf:
        zf.writestr(name, data)
    return buf.getvalue()


R_ONE = report_xml(
    "Receiver One",
    "r1-0001",
    [("192.0.2.10", 5, "none", "pass", "pass"), ("198.51.100.7", 2, "none", "fail", "fail")],
)
R_TWO = report_xml("Receiver Two", "r2-0001", [("192.0.2.10", 3, "none", "pass", "fail")])


def test_parse_report_reads_metadata_and_records():
    rep = tool.parse_report(R_ONE)
    assert (rep.org_name, rep.report_id, rep.begin, rep.end) == ("Receiver One", "r1-0001", BEGIN, END)
    assert (rep.policy_domain, rep.policy_p) == ("example.test", "none")
    assert rep.records[1] == {
        "source_ip": "198.51.100.7",
        "count": 2,
        "disposition": "none",
        "dkim": "fail",
        "spf": "fail",
        "header_from": "example.test",
    }


def test_parse_report_accepts_a_namespaced_feedback():
    rep = tool.parse_report(report_xml("Receiver Ns", "ns-1", [("203.0.113.5", 1, "none", "pass", "pass")], ns="urn:example:dmarc-2.0"))
    assert rep.records[0]["source_ip"] == "203.0.113.5"


@pytest.mark.parametrize(
    "doc",
    [
        b'<?xml version="1.0"?><!DOCTYPE feedback [<!ENTITY a "x">]><feedback/>',
        b"<feedback><report_metadata>",
        b"<other/>",
    ],
)
def test_parse_report_refuses_entities_and_bad_documents(doc):
    with pytest.raises(tool.ReportError):
        tool.parse_report(doc)


def test_mail_with_gzip_and_zip_attachments():
    reports, skipped = tool.reports_from_bytes(mail_with(gz(R_ONE), "one.xml.gz", "application", "gzip"), "a", 10_000)
    assert [r.org_name for r in reports] == ["Receiver One"] and skipped == []
    reports, skipped = tool.reports_from_bytes(mail_with(zipped("two.xml", R_TWO), "two.zip", "application", "zip"), "b", 10_000)
    assert [r.org_name for r in reports] == ["Receiver Two"] and skipped == []


def test_setup_notification_and_mail_without_report():
    assert tool.reports_from_bytes(b"Amazon SES setup notification", tool.SETUP_NOTIFICATION, 10_000) == ([], [])
    msg = EmailMessage()
    msg["Subject"] = "hello"
    msg.set_content("no attachment here")
    reports, skipped = tool.reports_from_bytes(msg.as_bytes(), "spam-1", 10_000)
    assert reports == [] and skipped == ["spam-1: no report attachment"]


def test_size_cap_skips_instead_of_failing():
    big = gz(R_ONE)
    reports, skipped = tool.reports_from_bytes(big, "big.xml.gz", 100)
    assert reports == [] and "larger than 100 bytes" in skipped[0]


def test_summary_counts_pass_fail_per_source_and_dedupes():
    reports = [tool.parse_report(R_ONE), tool.parse_report(R_ONE), tool.parse_report(R_TWO)]
    s = tool.summarize(reports)
    assert s["reports"] == 2
    assert s["reporters"] == ["Receiver One", "Receiver Two"]
    assert (s["messages"], s["dmarc_fail"]) == (10, 2)
    first, second = s["sources"]
    # Failing sources first.
    assert (first["source_ip"], first["dmarc_fail"], first["dmarc_pass"]) == ("198.51.100.7", 2, 0)
    assert second["source_ip"] == "192.0.2.10"
    assert (second["messages"], second["dkim_aligned_pass"], second["spf_aligned_pass"]) == (8, 8, 5)
    assert second["reporters"] == ["Receiver One", "Receiver Two"]


def test_since_filters_old_reports():
    s = tool.summarize([tool.parse_report(R_ONE)], since=END + 1)
    assert s["reports"] == 0 and s["sources"] == []


def write_folder(folder: Path) -> None:
    (folder / "aggregate").mkdir()
    (folder / "aggregate" / "msg-1").write_bytes(mail_with(gz(R_ONE), "one.xml.gz", "application", "gzip"))
    (folder / "aggregate" / "msg-2").write_bytes(mail_with(zipped("two.xml", R_TWO), "two.zip", "application", "zip"))
    (folder / "aggregate" / tool.SETUP_NOTIFICATION).write_bytes(b"setup")
    (folder / "raw.xml").write_bytes(R_TWO)  # a duplicate report as a plain file


def test_cli_dir_text_and_fail_on_fail(tmp_path, capsys):
    write_folder(tmp_path)
    assert tool.main(["--dir", str(tmp_path)]) == 0
    out = capsys.readouterr().out
    assert "2 report(s) from 2 reporter(s), 2025-12-03 .. 2025-12-03 (UTC)" in out
    assert "198.51.100.7" in out and "FAIL" in out
    assert tool.main(["--dir", str(tmp_path), "--fail-on-fail"]) == 1


def test_cli_json(tmp_path, capsys):
    write_folder(tmp_path)
    assert tool.main(["--dir", str(tmp_path), "--json"]) == 0
    data = json.loads(capsys.readouterr().out)
    assert data["dmarc_fail"] == 2 and data["skipped"] == []


def test_cli_since_days_uses_now(tmp_path, capsys):
    write_folder(tmp_path)
    late = dt.datetime.fromtimestamp(END, tz=dt.timezone.utc) + dt.timedelta(days=3)
    assert tool.main(["--dir", str(tmp_path), "--since-days", "1", "--json"], now=late) == 0
    assert json.loads(capsys.readouterr().out)["reports"] == 0


def test_cli_s3_derives_bucket_and_downloads(tmp_path, capsys):
    calls: list[list[str]] = []

    def fake(cmd: list[str]) -> subprocess.CompletedProcess:
        calls.append(cmd)
        if cmd[1:3] == ["sts", "get-caller-identity"]:
            return subprocess.CompletedProcess(cmd, 0, stdout="111111111111\n", stderr="")
        dest = Path(cmd[4])
        (dest / "msg-1").write_bytes(mail_with(gz(R_ONE), "one.xml.gz", "application", "gzip"))
        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

    assert tool.main(["--profile", "p1", "--region", "us-west-1"], run=fake) == 0
    assert calls[1][:4] == ["aws", "s3", "cp", "s3://aa-cis-dev-dmarc-reports-111111111111/aggregate/"]
    assert calls[1][-4:] == ["--profile", "p1", "--region", "us-west-1"]
    assert "Receiver One" in capsys.readouterr().out


def test_cli_s3_failure_exits_2(capsys):
    def fake(cmd):
        return subprocess.CompletedProcess(cmd, 255, stdout="", stderr="token expired")

    assert tool.main(["--bucket", "b1"], run=fake) == 2
    assert "aws s3 cp failed: token expired" in capsys.readouterr().err
