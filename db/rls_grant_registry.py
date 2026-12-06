"""Rule g allowlist of the X2 RLS catalogue guard, generated from the owner registry db/owners.yaml (AA-1266).

Why. Rule g of db/rls_catalogue_rules.py (byte copy of AA-CIS-App tests/integration/rls_catalogue_rules.py) flags every
grant on one owner's schema, relation or column to another owner's role. Every intended cross-owner grant is already
declared once, in db/owners.yaml `consumer_grants` / `owner_grants` (schema-ownership rule 2; the isolation probe
checks the contract ones on Dev). The hand list of rule g in the rules file had to repeat each of them and fell
behind: booking.v_place_addons:tripplanner (bk-068) was a Dev violation for weeks although owners.yaml declared it.
From here on the Dev checks (db/gen_schema_reference.py, db/check_rls_allowlist.py) use the rules file's ALLOWLIST
plus the entries below, generated from the registry; the CIS CI replay keeps reading the rules file alone (it only
builds CIS objects, whose entries stay there).

What becomes an entry. Each registry row with status `contract` (a `grandfathered` row is a read X4 revoked: a grant
back must show as a violation), keyed as rule g keys it (`<object>:<grantee>`):
  * `shared (schema)`                      -> `shared:<grantee>`
  * `catalog.* (schema + views)`           -> `catalog:<grantee>` and `catalog.*:<grantee>`
  * `booking.v_x` / `a.t, a.u`             -> `booking.v_x:<grantee>` (each one) and the schema key `booking:<grantee>`
                                              (a relation grant is unusable without USAGE on its schema)
  * `a.t (c1, c2)` / `a.t (columns)`       -> `a.t.c1:<grantee>`, `a.t.c2:<grantee>` / `a.t.*:<grantee>`, schema key
  * `geo.name_norm(text)` (a function)     -> nothing: functions are not in the dump, rule g never sees them
One line of reason per entry, naming the registry list and the source; a schema key shared by several rows lists
their creating keys (expected_from, else the source).

Stale entries. A registry entry that matches nothing on Dev is not stale: the registry is the declaration, and its
contract grants are checked on Dev by the isolation probe (consumer.contract_grants cells, pending until the creating
key is registered). check() leaves them out of `stale`; hand entries of the rules file are checked as before.

Mirror. db/owners.yaml needs PyYAML; the Dev checks run with the standard library only. So the entries live in the
committed db/rls_grant_registry.json, written by this module, and db/tests/test_rls_grant_registry.py (PyYAML, like
test_owners_registry.py) fails when the file differs from a fresh render. After an owners.yaml grant change:
  python3 db/rls_grant_registry.py --write      # needs PyYAML
  python3 db/rls_grant_registry.py --check      # exit 1 when db/rls_grant_registry.json is out of date
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
from typing import Optional

DB_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(DB_DIR))

import rls_catalogue_rules as rls  # noqa: E402

REGISTRY_YAML = DB_DIR / "owners.yaml"
MIRROR = DB_DIR / "rls_grant_registry.json"
LISTS = ("consumer_grants", "owner_grants")
RULE = "g"

_NAME = r"[a-z_][a-z0-9_]*"
_FUNCTION_RE = re.compile(rf"^{_NAME}\.{_NAME}\([^)]*\)$")
_OBJECT_RE = re.compile(r"^(?P<names>[^()]+?)\s*(?:\((?P<note>[^()]*)\))?$")
_QUAL_RE = re.compile(rf"^{_NAME}(\.({_NAME}|\*))?$")


class RegistryError(ValueError):
    """An owners.yaml grant row whose object this module cannot read."""


def object_keys(obj: str) -> tuple[list[str], list[str]]:
    """Pure: (schema keys, relation / column keys) rule g gives the grants of one registry `object` text, without the
    grantee. A function gives neither. Raises RegistryError on a text it cannot read."""
    text = " ".join(str(obj).split())
    if _FUNCTION_RE.match(text):
        return [], []
    m = _OBJECT_RE.match(text)
    if not m:
        raise RegistryError(f"cannot read object {obj!r}")
    names = [n.strip() for n in m.group("names").split(",") if n.strip()]
    note = (m.group("note") or "").strip()
    if not names or any(not _QUAL_RE.match(n) for n in names):
        raise RegistryError(f"cannot read object {obj!r}: expected schema or schema.name, comma-separated")
    schemas, keys = [], []
    for n in names:
        schema = n.split(".", 1)[0]
        if note == "schema":
            if "." in n:
                raise RegistryError(f"object {obj!r}: '(schema)' names a schema, not {n}")
            schemas.append(schema)
            continue
        if "." not in n:
            raise RegistryError(f"object {obj!r}: {n} is a schema; write '{n} (schema)'")
        schemas.append(schema)
        if note in ("", "schema + views"):
            keys.append(n)
        elif note == "columns":
            keys.append(f"{n}.*")
        else:
            cols = [c.strip() for c in note.split(",") if c.strip()]
            if not cols or any(not re.fullmatch(_NAME, c) for c in cols):
                raise RegistryError(f"object {obj!r}: cannot read the note ({note})")
            keys += [f"{n}.{c}" for c in cols]
    return sorted(set(schemas)), keys


def entries(registry: dict) -> dict[str, str]:
    """Pure: the rule g allowlist entries ({key: one-line reason}) of every contract grant row of the registry."""
    out: dict[str, str] = {}
    schema_sources: dict[str, dict[str, set]] = {}
    for owner, o in sorted((registry.get("owners") or {}).items()):
        for lst in LISTS:
            for row in o.get(lst) or []:
                if row.get("status") != "contract":
                    continue
                grantee = row["grantee"]
                schemas, keys = object_keys(row["object"])
                where = f"owners.yaml {owner} {lst}"
                source = " ".join(str(row.get("source", "")).split())
                for k in keys:
                    out.setdefault(f"{k}:{grantee}",
                                   f"contract ({where}): {row['privilege']} on {row['object']} ({source})")
                label = str(row.get("expected_from") or source.split(" (", 1)[0])
                for s in schemas:
                    schema_sources.setdefault(f"{s}:{grantee}", {}).setdefault(where, set()).add(label)
    for key, by_list in schema_sources.items():
        out.setdefault(key, "contract: USAGE on the schema for the grants of " + "; ".join(
            f"{where} ({', '.join(sorted(labels))})" for where, labels in sorted(by_list.items())))
    return {k: out[k] for k in sorted(out)}


def render(registry: dict) -> str:
    """The text of db/rls_grant_registry.json for this registry (deterministic)."""
    data = {"about": ("Generated by db/rls_grant_registry.py from db/owners.yaml (AA-1266): the rule g allowlist "
                      "entries of the X2 RLS catalogue guard, one per contract grant of consumer_grants / "
                      "owner_grants. Do not edit by hand: change owners.yaml, then run python3 "
                      "db/rls_grant_registry.py --write."),
            RULE: entries(registry)}
    return json.dumps(data, indent=1, sort_keys=True) + "\n"


def load(path: Path = MIRROR) -> dict[str, str]:
    """The committed entries (standard library only). A missing file is an empty registry."""
    if not path.is_file():
        return {}
    data = json.loads(path.read_text(encoding="utf-8"))
    al = data.get(RULE) or {}
    if not isinstance(al, dict):
        raise RegistryError(f"{path}: `{RULE}` must be an object")
    return dict(al)


def allowlist(registry_entries: Optional[dict] = None, base: Optional[dict] = None) -> dict:
    """The allowlist the Dev checks use: the rules file's ALLOWLIST (or `base`) plus the registry entries for rule g.
    A key in both keeps the registry's reason."""
    reg = load() if registry_entries is None else registry_entries
    return rls.merge_allowlists(rls.ALLOWLIST if base is None else base, {RULE: reg})


def check(dump: dict, registry_entries: Optional[dict] = None, base: Optional[dict] = None) -> rls.Result:
    """rls.check with allowlist(); registry entries never count as stale (see the module text)."""
    reg = load() if registry_entries is None else registry_entries
    result = rls.check(dump, allowlist(reg, base))
    stale = [(r, k) for r, k in result.stale if not (r == RULE and k in reg)]
    return rls.Result(result.violations, result.allowlisted, stale)


def main(argv: Optional[list] = None, out=sys.stdout) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--write", action="store_true", help=f"write {MIRROR.name} from owners.yaml")
    mode.add_argument("--check", action="store_true", help=f"exit 1 when {MIRROR.name} differs from owners.yaml")
    args = parser.parse_args(argv)
    try:
        import yaml
    except ImportError:
        print("PyYAML is not installed (pip install pyyaml==6.0.2)", file=out)
        return 2
    registry = yaml.safe_load(REGISTRY_YAML.read_text(encoding="utf-8"))
    text = render(registry)
    if args.write:
        MIRROR.write_text(text, encoding="utf-8")
        print(f"wrote {MIRROR.name}: {len(entries(registry))} rule g entry(ies)", file=out)
        return 0
    current = MIRROR.read_text(encoding="utf-8") if MIRROR.is_file() else ""
    if current != text:
        print(f"FAIL  db/{MIRROR.name} differs from db/owners.yaml: run python3 db/rls_grant_registry.py --write",
              file=out)
        return 1
    print(f"ok  db/{MIRROR.name} matches db/owners.yaml ({len(entries(registry))} rule g entry(ies))", file=out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
