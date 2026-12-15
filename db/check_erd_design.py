"""Design ERD page check for migration copies (AA-1425, lesson S250 tp-019). No network, no DB.

A hand-written design page (AA-Ecosys docs/architecture/erd/design/<schema>.md) whose marker says enforce=true must
change together with the tables of its schema. db/check_erd_drift.py finds the drift only after the apply, as a red DB
Schema Dump; this check finds it on the copy PR. For every enforce=true page:

  * each table of the schema that the owner copies create (or rename to) and do not drop again has its box (a name with
    an attribute block) on the page;
  * a table the copies drop (or rename away) has no box or reference on the page any more.

The SQL reading is check_retention_rows.created_tables (static CREATE / DROP / RENAME statements; a PARTITION OF child,
a TEMP table and dynamic SQL are out of scope). Foreign keys and keys stay with check_erd_drift.py after the apply.
With --files only the named copies are judged (the ones a PR adds or changes), so a page that is already behind shows
in the nightly drift report, not on an unrelated copy PR.

Usage:
  python3 db/check_erd_design.py DESIGN [DESIGN ...] [--files db/migrations/<owner>/NNN_x.sql ...]
      DESIGN = a page file, or a directory of them (README.md skipped); no --files = every copy

Exit: 0 every enforced page matches (or no page is enforced), 1 a page is out of date, 2 a page or the directory is
missing, or an enforced page has no readable table (fail closed).
"""
from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path
from typing import Optional

sys.path.insert(0, str(Path(__file__).resolve().parent))

import check_erd_drift as drift  # noqa: E402
import check_retention_rows as rows  # noqa: E402
import run_migration  # noqa: E402

ROOT_PAGES = "docs/architecture/erd/design"


def removed_tables(sql_files: list[tuple[str, str]], default_schema: str) -> dict[str, str]:
    """{table: 'file:line'} of every table a DROP TABLE or RENAME TO of the files takes away (the last one wins)."""
    gone: dict[str, str] = {}
    for rel, sql in sql_files:
        for st in run_migration.split_statements(sql):
            code = rows._code(st)
            m = rows.DROP_RE.match(code)
            if m:
                for raw in m.group(1).split(","):
                    gone[rows.qualify(raw, default_schema)] = f"{rel}:{st.line}"
                continue
            m = rows.RENAME_RE.match(code)
            if m:
                gone[rows.qualify(m.group(1), default_schema)] = f"{rel}:{st.line}"
    return gone


def check(design: drift.Design, files: dict[str, list[tuple[str, str]]], only: Optional[set] = None) -> list[str]:
    """Errors of one enforced page against the copies of every owner dir ({dir: [(path, sql)]}); `only` = the paths
    whose statements are judged (None = every copy)."""
    created: dict[str, str] = {}
    gone: dict[str, str] = {}
    for d, sql_files in files.items():
        created.update(rows.created_tables(sql_files, rows.RETENTION_OWNERS[d]))
        gone.update(removed_tables(sql_files, rows.RETENTION_OWNERS[d]))

    def judged(where: str) -> bool:
        return only is None or where.rsplit(":", 1)[0] in only

    page = f"AA-Ecosys {ROOT_PAGES}/{os.path.basename(design.path)}"
    fix = "(root PR, merged to master first), then re-run this check"
    prefix = f"{design.schema}."
    errors = []
    for table, where in sorted(created.items()):
        if judged(where) and table.startswith(prefix) and table[len(prefix):] not in design.tables:
            errors.append(f"{where}: table {table} has no box on the enforced design page {page}: add it {fix}")
    for table, where in sorted(gone.items()):
        name = table[len(prefix):]
        if judged(where) and table.startswith(prefix) and table not in created \
                and (name in design.tables or name in design.references):
            errors.append(f"{where}: table {table} is dropped or renamed but still on the enforced design page "
                          f"{page}: remove it {fix}")
    return errors


def main(argv: Optional[list[str]] = None, repo_root: Optional[Path] = None, out=None) -> int:
    out = out or sys.stdout
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("design", nargs="+", help="design page files, or a directory of them")
    parser.add_argument("--files", nargs="*", default=None, help="judge only these copies (repo-relative paths)")
    args = parser.parse_args(argv)
    only = None if args.files is None else set(args.files)
    files = rows.scoped_files(repo_root or Path(__file__).resolve().parent.parent)
    errors, enforced = [], []
    try:
        paths = drift.design_files(args.design)
        if not paths:
            raise OSError("no design page found")
        for path in paths:
            design = drift.parse_design(Path(path).read_text(encoding="utf-8"), path)
            if not design.enforce:
                continue
            if not design.schema or not design.tables:
                raise OSError(f"{path}: enforced page without a schema or a table box")
            enforced.append(design.schema)
            errors += check(design, files, only)
    except (OSError, UnicodeDecodeError) as e:
        print(f"FAIL  design pages: {e}", file=out)
        return 2
    for e in errors:
        print(f"FAIL  {e}", file=out)
        if os.environ.get("GITHUB_ACTIONS") == "true":
            print(f"::error file={e.split(':', 1)[0]}::{e}", file=out)
    print(f"enforced design pages: {', '.join(enforced) or 'none'}; {len(errors)} table(s) out of date", file=out)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
