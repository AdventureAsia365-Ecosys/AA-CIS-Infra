"""Unit tests for db/check_erd_design.py (AA-1425, lesson S250: tp-019 without its design page)."""
import io
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import check_erd_design as ced  # noqa: E402

PAGE = """<!-- erd-design schema=tripplanner enforce={enforce} -->

```mermaid
erDiagram
    sessions {{
        uuid id PK
    }}
{extra}```
"""
BOX = "    traveller_accounts {\n        uuid id PK\n    }\n"
CREATE = "BEGIN;\nCREATE TABLE IF NOT EXISTS tripplanner.traveller_accounts (id uuid PRIMARY KEY);\nCOMMIT;\n"
DROP = "-- migrate: destructive\nBEGIN;\nDROP TABLE IF EXISTS tripplanner.traveller_accounts;\nCOMMIT;\n"
RENAME = "BEGIN;\nALTER TABLE tripplanner.traveller_accounts RENAME TO guests;\nCOMMIT;\n"
COPY = "db/migrations/tripplanner/019_accounts.sql"


class ErdDesignTest(unittest.TestCase):
    def run_check(self, copies, extra="", enforce="true", files=None):
        with tempfile.TemporaryDirectory() as tmp:
            repo, design = Path(tmp) / "repo", Path(tmp) / "design"
            design.mkdir()
            (design / "README.md").write_text("no marker here\n", encoding="utf-8")
            (design / "tripplanner.md").write_text(PAGE.format(enforce=enforce, extra=extra), encoding="utf-8")
            for rel, sql in copies.items():
                (repo / rel).parent.mkdir(parents=True, exist_ok=True)
                (repo / rel).write_text(sql, encoding="utf-8")
            out = io.StringIO()
            argv = [str(design)] + ([] if files is None else ["--files", *files])
            return ced.main(argv, repo_root=repo, out=out), out.getvalue()

    def test_a_new_table_missing_from_an_enforced_page_fails(self):
        code, out = self.run_check({COPY: CREATE}, files=[COPY])
        self.assertEqual(code, 1, out)
        self.assertIn("tripplanner.traveller_accounts has no box", out)

    def test_a_page_that_lists_it_or_is_not_enforced_passes(self):
        self.assertEqual(self.run_check({COPY: CREATE}, extra=BOX, files=[COPY])[0], 0)
        self.assertEqual(self.run_check({COPY: CREATE}, enforce="false", files=[COPY])[0], 0)

    def test_a_dropped_or_renamed_table_still_on_the_page_fails(self):
        for sql in (DROP, RENAME):
            later = "db/migrations/tripplanner/020_gone.sql"
            code, out = self.run_check({COPY: CREATE, later: sql}, extra=BOX, files=[later])
            self.assertEqual(code, 1, out)
            self.assertIn("dropped or renamed", out)
        self.assertEqual(self.run_check({COPY: CREATE, later: DROP}, files=[COPY, later])[0], 0)

    def test_only_the_named_copies_are_judged(self):
        other = "db/migrations/tripplanner/021_other.sql"
        copies = {COPY: CREATE, other: "BEGIN;\nALTER TABLE tripplanner.sessions ADD COLUMN note text;\nCOMMIT;\n"}
        self.assertEqual(self.run_check(copies, files=[other])[0], 0)
        self.assertEqual(self.run_check(copies)[0], 1)            # no --files: every copy

    def test_other_schemas_are_not_judged_against_the_page(self):
        crm = "db/migrations/crm/001_x.sql"
        self.assertEqual(self.run_check({crm: "BEGIN;\nCREATE TABLE crm.demo (id int);\nCOMMIT;\n"}, files=[crm])[0], 0)

    def test_missing_or_empty_pages_fail_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(ced.main([tmp], repo_root=Path(tmp), out=io.StringIO()), 2)
            page = Path(tmp) / "x.md"
            page.write_text("<!-- erd-design schema=tripplanner enforce=true -->\n", encoding="utf-8")
            self.assertEqual(ced.main([str(page)], repo_root=Path(tmp), out=io.StringIO()), 2)


if __name__ == "__main__":
    unittest.main()
