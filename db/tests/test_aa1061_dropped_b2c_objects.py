"""AA-1061: no live script, probe cell, allowlist key or workflow of this repo names an object Booking bk-076 dropped.

bk-076 (applied on Dev 2026-11-29) retired the B2C half of booking.*: the customer tables, the customer invoice /
payment tables, their views and sequences, and trip_cases.customer_id. A run-script, probe or nightly workflow that
still reads one of them fails with 42P01 (or reports a stale rule), so the dropped set is read from the copied
migration itself and every live file is checked against it. Applied migrations (db/migrations/) are history and are
never edited; tests may build their own throw-away tables. Comment lines are history too (the RLS rules file is a byte
copy of the CIS file and keeps a note about the entry it removed).
Run: python3 -m unittest discover -s db/tests -v
"""
import re
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

import isolation_probe as probe  # noqa: E402
import rls_catalogue_rules as rules  # noqa: E402

ROOT = HERE.parent.parent
BK076 = ROOT / "db" / "migrations" / "booking" / "076_aa1037_retire_b2c.sql"
DROP_RE = re.compile(r"^DROP (?:TABLE|VIEW|SEQUENCE) IF EXISTS (booking\.[a-z_]+);", re.M)

# Files that run against the live database (scripts, probes, gates, workflows), not history and not tests.
LIVE_GLOBS = ("db/*.py", "db/scripts/*.py", "db/*.yaml", ".github/workflows/*.yml", ".github/scripts/*")


def dropped() -> set[str]:
    return set(DROP_RE.findall(BK076.read_text()))


def live_files() -> list[Path]:
    return sorted({p for g in LIVE_GLOBS for p in ROOT.glob(g) if p.is_file()})


def _hits(text: str, names: set[str]) -> list[str]:
    pattern = re.compile(r"\b(" + "|".join(re.escape(n) for n in sorted(names)) + r")\b")
    out = []
    for no, line in enumerate(text.splitlines(), 1):
        if line.lstrip().startswith(("#", "--")):
            continue
        out += [f"{no}: {m}" for m in pattern.findall(line)]
    return out


class DroppedSetTest(unittest.TestCase):
    def test_the_dropped_set_is_read_from_the_migration(self):
        # A parse that silently finds nothing would make every check below pass: pin the known core of the set.
        names = dropped()
        for name in ("booking.customers", "booking.customer_identities", "booking.customer_otps",
                     "booking.customer_sessions", "booking.media_files", "booking.invoices",
                     "booking.invoice_items", "booking.payment_schedule", "booking.payments",
                     "booking.v_ops_inquiry_inbox", "booking.v_customer_summary"):
            self.assertIn(name, names)
        # kept on purpose: the trip cases, the archive bk-076 creates, the agency invoice numbering
        for name in ("booking.trip_cases", "booking.retired_b2c_record", "booking.invoice_sequence"):
            self.assertNotIn(name, names)

    def test_hits_skip_comment_lines_only(self):
        names = {"booking.gone"}
        self.assertEqual(_hits("# booking.gone was dropped\n-- booking.gone too", names), [])
        self.assertEqual(_hits("SELECT 1 FROM booking.gone", names), ["1: booking.gone"])
        self.assertEqual(_hits("SELECT 1 FROM booking.gone_not", names), [])


class LiveFilesTest(unittest.TestCase):
    def test_no_live_file_names_a_dropped_object(self):
        names = dropped()
        files = live_files()
        self.assertTrue(any(p.name == "isolation_probe.py" for p in files))
        offenders = {}
        for path in files:
            found = _hits(path.read_text(errors="replace"), names)
            if found:
                offenders[str(path.relative_to(ROOT))] = found
        self.assertEqual(offenders, {})

    def test_no_allowlist_key_names_a_dropped_object(self):
        names = dropped()
        keys = [k for entries in rules.ALLOWLIST.values() for k in entries]
        self.assertEqual([k for k in keys if k.split(":", 1)[0] in names], [])

    def test_no_probe_cell_reads_a_dropped_object(self):
        names = dropped()
        self.assertEqual([c for c in probe.CONSUMER_GRANTS if c[2] in names], [])
        self.assertEqual([c for c in probe.CROSS_APP if c[1] in names], [])
        owner_only = {r for o in probe.OWNERS.values() for rp in o.runtime_privileges for r in rp.owner_only}
        self.assertEqual(owner_only & names, set())

    def test_the_retired_live_checks_are_gone(self):
        # The AA-682 S1..S5 live checks wrote and read the B2C customer and money tables (retired, AA-1061).
        self.assertEqual(sorted(p.name for p in (ROOT / "db" / "scripts").glob("aa682_*")), [])


if __name__ == "__main__":
    unittest.main()
