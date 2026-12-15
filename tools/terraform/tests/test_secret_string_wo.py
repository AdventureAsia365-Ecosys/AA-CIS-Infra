"""A secret set outside Terraform uses the write-only argument (AA-1425, lesson S296 AA-1182).

`lifecycle { ignore_changes = [secret_string] }` does not keep the live value out of the state: every refresh reads
the current value back into state. So an aws_secretsmanager_secret_version that Terraform only seeds with a placeholder
(a literal string such as "REPLACE_ME") or whose secret_string is ignored must use secret_string_wo +
secret_string_wo_version (as modules/elasticache and the TripPlanner lead webhook key do), or the secret is created
outside Terraform. Offline: scans the .tf files of accounts/ and modules/.

The one existing case waits in KNOWN until it moves to secret_string_wo; an entry that no longer violates must be
removed (the test says so), so the list only shrinks.

Run: python3 -m pytest -p no:cacheprovider -q tools/terraform/tests/test_secret_string_wo.py
"""
from __future__ import annotations

import os
import re
import sys
import textwrap

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
sys.path.insert(0, os.path.abspath(os.path.join(HERE, "..")))
from iam_trust_inventory import _blocks, _strip_comments, _sub_blocks, _value_after  # noqa: E402

# "<path>:<resource name>" -> why it waits (dated). Remove the entry in the PR that moves it to secret_string_wo.
KNOWN = {
    "modules/environment/tripplanner.tf:tripplanner_db": "2026-12-15 AA-1425: TripPlanner DSN seeded with REPLACE_ME, "
                                                          "value set by CLI; move to secret_string_wo (AA-1182 follow-up)",
}
PLACEHOLDER = re.compile(r"REPLACE|CHANGE_?ME|PLACEHOLDER|TODO|DUMMY", re.I)


def _is_placeholder(expr: str) -> bool:
    expr = expr.strip()
    literal = expr.startswith('"') and expr.endswith('"') and "${" not in expr
    return literal or bool(PLACEHOLDER.search(expr))


def secret_version_findings(files: dict[str, str]) -> list[str]:
    """{path: text} -> '<path>:<name>' of each secret version with a placeholder or an ignored secret_string and no
    secret_string_wo."""
    found = []
    for path, raw in sorted(files.items()):
        for name, body in _blocks(_strip_comments(raw), 'resource "aws_secretsmanager_secret_version"'):
            if re.search(r"\bsecret_string_wo\s*=", body):
                continue
            value = _value_after(body, "secret_string")
            ignored = any(re.search(r"\bsecret_string\b", _value_after(lc, "ignore_changes") or "")
                          for lc in _sub_blocks(body, "lifecycle"))
            if ignored or (value is not None and _is_placeholder(value)):
                found.append(f"{path}:{name}")
    return found


def _repo_tf() -> dict[str, str]:
    files = {}
    for top in ("accounts", "modules"):
        for base, dirs, names in os.walk(os.path.join(REPO_ROOT, top)):
            dirs[:] = [d for d in dirs if not d.startswith(".")]
            for n in names:
                if n.endswith(".tf"):
                    p = os.path.join(base, n)
                    with open(p, encoding="utf-8") as fh:
                        files[os.path.relpath(p, REPO_ROOT).replace(os.sep, "/")] = fh.read()
    return files


BAD = [
    '''
    resource "aws_secretsmanager_secret_version" "dsn" {
      secret_id     = aws_secretsmanager_secret.dsn.id
      secret_string = "REPLACE_ME"
      lifecycle {
        ignore_changes = [secret_string]
      }
    }
    ''',
    '''
    resource "aws_secretsmanager_secret_version" "dsn" {
      secret_id     = aws_secretsmanager_secret.dsn.id
      secret_string = jsonencode({ url = "set-by-cli" })
      lifecycle {
        ignore_changes = [secret_string, version_stages]
      }
    }
    ''',
    '''
    resource "aws_secretsmanager_secret_version" "dsn" {
      secret_id     = aws_secretsmanager_secret.dsn.id
      secret_string = jsonencode({ key = "CHANGE_ME" })
    }
    ''',
]

GOOD = [
    '''
    resource "aws_secretsmanager_secret_version" "key" {
      secret_id                = aws_secretsmanager_secret.key.id
      secret_string_wo         = ephemeral.random_password.key.result
      secret_string_wo_version = var.key_version
    }
    ''',
    '''
    resource "aws_secretsmanager_secret_version" "generated" {
      secret_id     = aws_secretsmanager_secret.generated.id
      secret_string = random_password.generated.result
    }
    ''',
]


@pytest.mark.parametrize("tf", BAD)
def test_a_placeholder_or_ignored_secret_string_is_refused(tf):
    assert secret_version_findings({"demo.tf": textwrap.dedent(tf)}) == ["demo.tf:dsn"]


@pytest.mark.parametrize("tf", GOOD)
def test_write_only_or_a_generated_value_passes(tf):
    assert secret_version_findings({"demo.tf": textwrap.dedent(tf)}) == []


def test_this_repo_has_no_new_placeholder_secret_version():
    found = secret_version_findings(_repo_tf())
    new = [f for f in found if f not in KNOWN]
    assert not new, ("use secret_string_wo + secret_string_wo_version (ignore_changes still writes the live value to "
                     f"state, lesson AA-1182): {new}")
    stale = [k for k in KNOWN if k not in found]
    assert not stale, f"no longer a placeholder: remove from KNOWN in this test: {stale}"


def test_known_entries_are_dated_with_an_issue():
    for key, why in KNOWN.items():
        assert re.match(r"\d{4}-\d{2}-\d{2} AA-\d+", why), key
