"""AA-1266: rule g allowlist entries generated from the owners.yaml grant registry (db/rls_grant_registry.py).

Covered: how a registry `object` text becomes rule g keys (schema, schema + views, one or more relations, columns,
functions left out, unreadable texts refused); only contract rows count; the schema key a relation grant implies; the
Dev check allowlists a declared grant and still reports an undeclared one; a registry entry is never stale while a hand
entry still is; the committed db/rls_grant_registry.json equals a fresh render of db/owners.yaml (needs PyYAML, like
test_owners_registry.py: skipped without it, CI installs it).

Fixture objects are invented (v_demo_*); schemas and roles are the real owners, since rule g keys on them.
Run: python3 -m unittest discover -s db/tests -v
"""
import io
import json
import sys
import unittest
from pathlib import Path

DB = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(DB))

import rls_catalogue_rules as rls  # noqa: E402
import rls_grant_registry as rgr  # noqa: E402


def row(grantee, obj, status="contract", privilege="USAGE, SELECT", source="bk-901 (fixture)", **extra):
    return {"grantee": grantee, "privilege": privilege, "object": obj, "status": status, "source": source, **extra}


def registry(**owners):
    return {"owners": owners}


def view(grants=()):
    return {"kind": "view", "rls": False, "columns": [{"name": "id"}], "policies": [], "constraints": [],
            "grants": list(grants), "column_grants": []}


def dump(relations, schema_grants=None):
    schema_grants = schema_grants or {}
    return {"format": 2, "schemas": [{"schema": s, "grants": schema_grants.get(s, [])} for s in sorted(relations)],
            "relations": relations}


class ObjectKeys(unittest.TestCase):
    def test_schema_only(self):
        self.assertEqual(rgr.object_keys("shared (schema)"), (["shared"], []))

    def test_schema_and_views_wildcard(self):
        self.assertEqual(rgr.object_keys("catalog.* (schema + views)"), (["catalog"], ["catalog.*"]))

    def test_one_and_several_relations(self):
        self.assertEqual(rgr.object_keys("booking.v_demo_addons"), (["booking"], ["booking.v_demo_addons"]))
        self.assertEqual(rgr.object_keys("shared.demo_a, shared.demo_b"), (["shared"], ["shared.demo_a",
                                                                                         "shared.demo_b"]))

    def test_columns(self):
        self.assertEqual(rgr.object_keys("silver_aa_internal.demo_tours (tour_ref, region)"),
                         (["silver_aa_internal"], ["silver_aa_internal.demo_tours.tour_ref",
                                                   "silver_aa_internal.demo_tours.region"]))
        self.assertEqual(rgr.object_keys("acp_contract.demo_a, acp_contract.demo_b (columns)"),
                         (["acp_contract"], ["acp_contract.demo_a.*", "acp_contract.demo_b.*"]))

    def test_a_function_gives_nothing(self):
        self.assertEqual(rgr.object_keys("geo.demo_norm(text)"), ([], []))

    def test_unreadable_texts_are_refused(self):
        for bad in ("booking", "booking.v_x (schema)", "Booking.V_X", "booking.v_x (two words)", ""):
            with self.subTest(bad=bad), self.assertRaises(rgr.RegistryError):
                rgr.object_keys(bad)


class Entries(unittest.TestCase):
    REG = registry(
        booking={"consumer_grants": [
            row("tripplanner", "booking.v_demo_addons", expected_from="bk-901"),
            row("cis_app", "booking.v_demo_ops", source="bk-902 (fixture)", expected_from="bk-902"),
            row("cis_app", "booking.v_demo_old", status="grandfathered", source="bk-903; revoked by bk-904")]},
        cis={"consumer_grants": [row("tripplanner", "shared.demo_cost_log", privilege="INSERT", source="901")],
             "owner_grants": [row("tp_owner", "shared (schema)", privilege="USAGE", source="902 (fixture)")]})

    def test_contract_rows_only(self):
        e = rgr.entries(self.REG)
        self.assertIn("booking.v_demo_addons:tripplanner", e)
        self.assertIn("booking.v_demo_ops:cis_app", e)
        self.assertNotIn("booking.v_demo_old:cis_app", e)          # grandfathered: a grant back is a violation

    def test_relation_grants_imply_the_schema_key(self):
        e = rgr.entries(self.REG)
        self.assertIn("booking:tripplanner", e)
        self.assertIn("booking:cis_app", e)
        self.assertIn("(bk-902)", e["booking:cis_app"])
        self.assertNotIn("bk-903", e["booking:cis_app"])
        self.assertIn("shared:tripplanner", e)                     # the INSERT row needs USAGE on shared
        self.assertIn("shared:tp_owner", e)

    def test_every_reason_is_one_line_and_names_the_registry(self):
        for key, reason in rgr.entries(self.REG).items():
            self.assertNotIn("\n", reason, key)
            self.assertIn("owners.yaml", reason, key)
        self.assertEqual(rls.check_allowlist({"g": rgr.entries(self.REG)}), [])

    def test_render_is_deterministic(self):
        self.assertEqual(rgr.render(self.REG), rgr.render(json.loads(json.dumps(self.REG))))
        self.assertEqual(json.loads(rgr.render(self.REG))["g"], rgr.entries(self.REG))


class DevCheck(unittest.TestCase):
    REG = {"booking.v_demo_addons:tripplanner": "contract (fixture)", "booking:tripplanner": "contract (fixture)",
           "booking.v_demo_never_applied:cis_app": "contract (fixture, its migration is not applied yet)"}

    def _dump(self):
        return dump({"booking": {"v_demo_addons": view([{"grantee": "tripplanner", "privileges": "SELECT"}])}},
                    {"booking": [{"grantee": "tripplanner", "privileges": "USAGE"}]})

    def test_undeclared_grant_is_a_violation(self):
        r = rgr.check(self._dump(), registry_entries={}, base={})
        self.assertEqual(sorted(f.key for f in r.violations), ["booking.v_demo_addons:tripplanner",
                                                               "booking:tripplanner"])

    def test_declared_grant_is_allowlisted(self):
        r = rgr.check(self._dump(), registry_entries=self.REG, base={})
        self.assertEqual(r.violations, [])
        self.assertEqual(len(r.allowlisted), 2)

    def test_registry_entries_are_never_stale_hand_entries_are(self):
        hand = {"g": {"booking.v_demo_dropped:cis_app": "fixture: hand entry of a dropped view"}}
        r = rgr.check(self._dump(), registry_entries=self.REG, base=hand)
        self.assertEqual(r.stale, [("g", "booking.v_demo_dropped:cis_app")])

    def test_registry_reason_wins_over_a_hand_duplicate(self):
        hand = {"g": {"booking:tripplanner": "fixture: hand reason"}}
        al = rgr.allowlist(self.REG, hand)
        self.assertEqual(al["g"]["booking:tripplanner"], "contract (fixture)")

    def test_committed_registry_covers_the_place_addons_contract(self):
        # The S305 Dev violation this module removes: declared in owners.yaml (bk-068), absent from the hand list.
        self.assertIn("booking.v_place_addons:tripplanner", rgr.load())
        self.assertNotIn("booking.v_place_addons:tripplanner", rls.ALLOWLIST["g"])

    def test_a_missing_mirror_is_an_empty_registry(self):
        self.assertEqual(rgr.load(DB / "no_such_registry.json"), {})


class CommittedMirror(unittest.TestCase):
    def test_json_matches_owners_yaml(self):
        try:
            import yaml  # noqa: F401
        except ImportError:
            self.skipTest("PyYAML is not installed (pip install pyyaml==6.0.2)")
        out = io.StringIO()
        self.assertEqual(rgr.main(["--check"], out=out), 0, out.getvalue())


if __name__ == "__main__":
    unittest.main()
