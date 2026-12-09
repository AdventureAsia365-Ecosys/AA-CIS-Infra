#!/usr/bin/env python3
"""Validate doc front-matter against docs/templates/frontmatter.schema.json (AA-888).

Default mode (CI, every docs PR):
  * every docs/**/*.md file, and a CONTEXT.md at the repo root (the app and Infra repos), that
    starts with a '---' block must validate against the schema;
  * catalog IDs must be unique (templates excluded, they share placeholder IDs);
  * (AA-1118) every runbook (docs/ops/runbooks/*.md) says whether it was tested: `last_tested` is a date, with
    `tested_where` and `tested_evidence` naming where it ran and what was tested, or the word `untested`;
  * (AA-1282, the S300 audit L6) a page for the business owner (audience `owner`) or under docs/legal/ still in
    `draft` with `last_reviewed` older than 60 days is a warning: owner and legal drafts must not go stale silently
    (read them and set `active`, or review them again). Warning only; never an error;
  * exit 1 on any error.

--freshness-report PATH (weekly schedule, warn-only):
  * writes a Markdown report of pages past last_reviewed + review_every_days (default 90),
    and of active runbooks whose last_tested is missing or older than 180 days;
  * prints ::warning annotations; always exits 0 unless the front-matter itself is broken.

Usage:
  python tools/docs/check_frontmatter.py
  python tools/docs/check_frontmatter.py --freshness-report freshness/freshness.md
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import sys
from pathlib import Path

import yaml
from jsonschema import Draft202012Validator, FormatChecker

from docslib import (
    REPO_ROOT,
    SOURCE_LANG,
    TRANSLATION_LANGS,
    Finding,
    emit,
    is_template,
    list_markdown,
    source_of_translation,
    split_front_matter,
    translation_lang,
)

SCHEMA_PATH = "docs/templates/frontmatter.schema.json"
# Pages that may carry catalog front-matter. CONTEXT.md sits at the root of each app and Infra repo
# (catalog ARCH-06-<repo>); the root repo has none, so this list changes nothing there.
SCOPE = ["docs", "CONTEXT.md"]
DEFAULT_REVIEW_DAYS = 90
RUNBOOK_TEST_DAYS = 180
# AA-1282: an owner or legal page left in draft longer than this (by last_reviewed) is a warning. A code constant like
# the two windows above: the root repo has no admin settings registry (follow-up in docs/implementation-notes/AA-1282.md).
DRAFT_OWNER_LEGAL_DAYS = 60
# Dated records (audits) are drafts by nature and are never re-read: left out.
DRAFT_SKIP_PREFIXES = ("docs/audits/", "docs/sessions/", "docs/archive/", "docs/linear-export/")
# AA-1118 (S282 audit R12): a runbook states whether it was ever run; null or a missing key is not an answer.
RUNBOOK_DIR = "docs/ops/runbooks/"
UNTESTED = "untested"


def _stringify_dates(value):
    """YAML turns 2026-10-19 into a date; the schema expects the ISO string. A date-time (a postmortem's
    detected_at with seconds) keeps its time and offset."""
    if isinstance(value, dt.datetime):
        return value.isoformat()
    if isinstance(value, dt.date):
        return value.isoformat()
    if isinstance(value, dict):
        return {k: _stringify_dates(v) for k, v in value.items()}
    if isinstance(value, list):
        return [_stringify_dates(v) for v in value]
    return value


def load_pages(root: Path) -> tuple[list[tuple[str, dict]], list[Finding]]:
    """Return ([(relpath, front_matter)], parse_errors) for pages in SCOPE with front-matter."""
    pages: list[tuple[str, dict]] = []
    errors: list[Finding] = []
    for relpath in list_markdown(SCOPE, root):
        text = (root / relpath).read_text(encoding="utf-8")
        try:
            raw, _ = split_front_matter(text)
        except ValueError as exc:
            errors.append(Finding(relpath, 1, "Front-matter", str(exc)))
            continue
        if raw is None:
            continue
        try:
            data = yaml.safe_load(raw)
        except yaml.YAMLError as exc:
            errors.append(Finding(relpath, 1, "Front-matter", f"YAML does not parse: {exc}"))
            continue
        if not isinstance(data, dict):
            errors.append(Finding(relpath, 1, "Front-matter", "front-matter must be a YAML mapping"))
            continue
        pages.append((relpath, _stringify_dates(data)))
    return pages, errors


def validate(root: Path, pages: list[tuple[str, dict]]) -> list[Finding]:
    schema = json.loads((root / SCHEMA_PATH).read_text(encoding="utf-8"))
    validator = Draft202012Validator(schema, format_checker=FormatChecker())
    errors: list[Finding] = []
    seen: dict[str, str] = {}
    by_path = dict(pages)
    for relpath, data in pages:
        for err in sorted(validator.iter_errors(data), key=lambda e: list(e.path)):
            where = ".".join(str(p) for p in err.path) or "(root)"
            errors.append(Finding(relpath, 1, "Front-matter", f"{where}: {err.message}"))
        lang = translation_lang(relpath)
        if lang is not None:
            # A translation shares the id of its English page, so it is not part of the unique-id check.
            errors += _check_translation(relpath, lang, data, by_path)
            continue
        if "translation_of" in data or data.get("lang", SOURCE_LANG) != SOURCE_LANG:
            errors.append(Finding(relpath, 1, "Front-matter",
                                  f"only a translation file (<name>.<lang>.md, lang one of {', '.join(TRANSLATION_LANGS)}) "
                                  f"may set translation_of or a lang other than {SOURCE_LANG}"))
        errors += _check_runbook(relpath, data)
        page_id = data.get("id")
        if isinstance(page_id, str) and not is_template(relpath):
            if page_id in seen:
                errors.append(
                    Finding(relpath, 1, "Front-matter", f"duplicate id {page_id} (also in {seen[page_id]})")
                )
            else:
                seen[page_id] = relpath
    return errors


def is_runbook_page(relpath: str) -> bool:
    return relpath.startswith(RUNBOOK_DIR) and relpath.endswith(".md") and not relpath.endswith("/README.md")


def _check_runbook(relpath: str, data: dict) -> list[Finding]:
    """AA-1118: last_tested is a date (with where and what) or `untested`; never null or missing."""
    if not is_runbook_page(relpath):
        return []
    tested = data.get("last_tested")
    if tested == UNTESTED:
        return []
    if tested is None:
        return [Finding(relpath, 1, "Runbook test",
                        "last_tested is missing or null: set the date the steps last ran (with tested_where and "
                        "tested_evidence) or `untested` (docs/STYLE.md, Runbooks and \"tested\")")]
    if _parse_date(tested) is None:
        return []  # the schema reports the bad format
    return [Finding(relpath, 1, "Runbook test", f"last_tested {tested} needs {key}: where it ran / what was tested")
            for key in ("tested_where", "tested_evidence") if not data.get(key)]


def _check_translation(relpath: str, lang: str, data: dict, by_path: dict[str, dict]) -> list[Finding]:
    """A <name>.<lang>.md page: lang matches the file name, translation_of names the English page next to it, and that
    page exists with the same id (docs/STYLE.md "Language")."""
    errors: list[Finding] = []
    source = source_of_translation(relpath)
    if data.get("lang") != lang:
        errors.append(Finding(relpath, 1, "Front-matter", f"a translation file named *.{lang}.md needs lang: {lang}"))
    if data.get("translation_of") != source:
        errors.append(Finding(relpath, 1, "Front-matter", f"translation_of must be {source} (the English page)"))
    english = by_path.get(source)
    if english is None:
        errors.append(Finding(relpath, 1, "Front-matter",
                              f"translation of {source}, but that page is missing or has no front-matter"))
    elif english.get("id") != data.get("id"):
        errors.append(Finding(relpath, 1, "Front-matter",
                              f"id {data.get('id')} differs from the English page ({english.get('id')} in {source})"))
    return errors


def _parse_date(value) -> dt.date | None:
    try:
        return dt.date.fromisoformat(str(value)) if value else None
    except ValueError:
        return None


def freshness(pages: list[tuple[str, dict]], today: dt.date) -> tuple[list[dict], list[dict]]:
    stale: list[dict] = []
    untested: list[dict] = []
    for relpath, data in pages:
        if is_template(relpath) or data.get("status") in ("superseded", "archived"):
            continue
        if data.get("generated") is True:
            continue  # the generator keeps it fresh; its own workflow is the check
        reviewed = _parse_date(data.get("last_reviewed"))
        window = data.get("review_every_days") or DEFAULT_REVIEW_DAYS
        if reviewed:
            due = reviewed + dt.timedelta(days=int(window))
            if today > due:
                stale.append(
                    {"path": relpath, "id": data.get("id"), "last_reviewed": reviewed.isoformat(),
                     "due": due.isoformat(), "overdue_days": (today - due).days}
                )
        is_runbook = "last_tested" in data
        if is_runbook and data.get("status") == "active":
            tested = _parse_date(data.get("last_tested"))
            if tested is None or (today - tested).days > RUNBOOK_TEST_DAYS:
                untested.append(
                    {"path": relpath, "id": data.get("id"),
                     "last_tested": tested.isoformat() if tested else "never",
                     "tested_where": data.get("tested_where") or "-"}
                )
    stale.sort(key=lambda r: -r["overdue_days"])
    return stale, untested


def stale_drafts(pages: list[tuple[str, dict]], today: dt.date) -> list[dict]:
    """Owner-audience and docs/legal/ pages still `draft` whose last_reviewed is more than DRAFT_OWNER_LEGAL_DAYS old."""
    out = []
    for relpath, data in pages:
        if data.get("status") != "draft" or is_template(relpath) or relpath.startswith(DRAFT_SKIP_PREFIXES):
            continue
        if "owner" not in (data.get("audience") or []) and not relpath.startswith("docs/legal/"):
            continue
        reviewed = _parse_date(data.get("last_reviewed"))
        age = (today - reviewed).days if reviewed else None
        if age is None or age > DRAFT_OWNER_LEGAL_DAYS:
            out.append({"path": relpath, "id": data.get("id"),
                        "last_reviewed": reviewed.isoformat() if reviewed else "never", "days": age})
    out.sort(key=lambda r: -(r["days"] or 10**6))
    return out


def write_report(path: Path, stale: list[dict], untested: list[dict], total: int, today: dt.date) -> None:
    lines = [
        "# Docs freshness report",
        "",
        f"Generated {today.isoformat()} by `.github/workflows/docs-lint.yml` (AA-888). "
        f"Pages checked: {total}. Rules: `last_reviewed` + `review_every_days` (default {DEFAULT_REVIEW_DAYS}); "
        f"active runbooks need `last_tested` within {RUNBOOK_TEST_DAYS} days. "
        "On Dev a stale `last_tested` is a warning, not an order to re-run (DM-9.3).",
        "",
        f"## Past review date ({len(stale)})",
        "",
    ]
    if stale:
        lines += ["| ID | Page | Last reviewed | Due | Days overdue |", "|---|---|---|---|---|"]
        lines += [
            f"| {r['id']} | `{r['path']}` | {r['last_reviewed']} | {r['due']} | {r['overdue_days']} |"
            for r in stale
        ]
    else:
        lines.append("None.")
    lines += ["", f"## Active runbooks without a recent test ({len(untested)})", ""]
    if untested:
        lines += ["| ID | Runbook | Last tested | Where |", "|---|---|---|---|"]
        lines += [f"| {r['id']} | `{r['path']}` | {r['last_tested']} | {r['tested_where']} |" for r in untested]
    else:
        lines.append("None.")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", type=Path, default=REPO_ROOT, help="repo root (default: this checkout)")
    parser.add_argument("--freshness-report", type=Path, help="write the weekly freshness report here")
    parser.add_argument("--today", type=dt.date.fromisoformat, default=dt.date.today(), help="override today (tests)")
    args = parser.parse_args(argv)
    root = args.root.resolve()

    pages, parse_errors = load_pages(root)
    errors = parse_errors + validate(root, pages)
    emit(errors, "error")
    drafts = stale_drafts(pages, args.today)
    emit([Finding(r["path"], 1, "Owner or legal draft gone stale",
                  f"{r['id']}: still draft, last_reviewed {r['last_reviewed']} (over {DRAFT_OWNER_LEGAL_DAYS} days); "
                  "read it and set status active, or review it again") for r in drafts], "warning")

    if args.freshness_report:
        stale, untested = freshness(pages, args.today)
        write_report(args.freshness_report, stale, untested, len(pages), args.today)
        emit([Finding(r["path"], 1, "Review overdue", f"{r['id']}: last_reviewed {r['last_reviewed']}, "
                      f"due {r['due']} ({r['overdue_days']} days overdue)") for r in stale], "warning")
        emit([Finding(r["path"], 1, "Runbook untested", f"{r['id']}: last_tested {r['last_tested']}")
              for r in untested], "warning")
        print(f"freshness: {len(pages)} pages, {len(stale)} past review, {len(untested)} runbooks untested")

    print(f"front-matter: {len(pages)} pages checked, {len(errors)} errors, {len(drafts)} stale owner/legal drafts")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
