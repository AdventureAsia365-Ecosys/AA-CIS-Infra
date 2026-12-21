"""Tests for tools/finops/tag_backfill.py (AA-1463, OC-113). Offline: stub Secrets Manager and RDS clients with
invented names; no AWS, no boto3 needed.

    python3 -m pytest -p no:cacheprovider -q tools/finops/tests
"""
from __future__ import annotations

import json
import os
import sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))

import tag_backfill as tb  # noqa: E402

ACCT = "1" * 12  # invented account id: must never reach the output
FULL = {"Environment": "dev", "Project": "aa-ecosys", "App": "cis", "Component": "api", "Owner": "tech-lead",
        "ManagedBy": "terraform", "CostCenter": "technology", "DataClassification": "restricted"}


def _tags(d: dict) -> list[dict]:
    return [{"Key": k, "Value": v} for k, v in d.items()]


def _secret(name: str, tags: dict | None = None, owner: str = "") -> dict:
    s = {"Name": name, "ARN": f"arn:aws:secretsmanager:us-west-1:{ACCT}:secret:{name}-AbCdEf"}
    if tags is not None:
        s["Tags"] = _tags(tags)
    if owner:
        s["OwningService"] = owner
    return s


class StubSm:
    """Two pages of secrets. Any value call fails the test: the tool must never read or write a value."""

    def __init__(self):
        self.pages = [
            {"NextToken": "p2", "SecretList": [
                _secret("acp/cms/tenant-one"),
                _secret("aa-cis/dev/e2e-test-sample", {"Purpose": "e2e"}),
                _secret("aa-cis/dev/openai-key"),
                _secret("aa-cis/dev/sample-vendor", {"Environment": "dev", "App": "cis", "ManagedBy": "ci"}),
            ]},
            {"SecretList": [
                _secret("crm/dev/e2e-test-crm/sample-owner", {"App": "crm"}),
                _secret("aa-ecosys/ops/sample-key", {"Environment": "shared-old"}),
                _secret("aa-llm/dev/sample-vendor"),
                _secret("booking/dev/database-url", dict(FULL, App="booking", Component="db")),
                _secret("tripplanner/dev/half-done", {"ManagedBy": "terraform", "App": "tripplanner"}),
                _secret("rds!db-example", {"Name": "x"}, owner="rds"),
                _secret("unknown/prefix/thing"),
            ]},
        ]
        self.tagged: list[tuple[str, list]] = []
        self.list_calls: list[dict] = []

    def list_secrets(self, **kw):
        self.list_calls.append(kw)
        page = self.pages[1] if kw.get("NextToken") == "p2" else self.pages[0]
        out = json.loads(json.dumps(page))
        for s in out["SecretList"]:  # reflect tags added by tag_resource
            for arn, tags in self.tagged:
                if arn == s["ARN"]:
                    have = {t["Key"]: t["Value"] for t in s.get("Tags", [])}
                    have.update({t["Key"]: t["Value"] for t in tags})
                    s["Tags"] = _tags(have)
        return out

    def tag_resource(self, SecretId, Tags):  # noqa: N803
        self.tagged.append((SecretId, Tags))

    def get_secret_value(self, **kw):  # pragma: no cover - must never be called
        raise AssertionError("the tool read a secret value")

    def put_secret_value(self, **kw):  # pragma: no cover - must never be called
        raise AssertionError("the tool wrote a secret value")


class StubRds:
    def __init__(self):
        self.tags = {"manual-snap-1": {"aa:retain": "true", "aa:purpose": "sample"}}
        self.added: list[tuple[str, list]] = []
        self.calls: list[dict] = []

    def describe_db_snapshots(self, **kw):
        self.calls.append(kw)
        return {"DBSnapshots": [
            {"DBSnapshotIdentifier": n, "DBSnapshotArn": f"arn:aws:rds:us-west-1:{ACCT}:snapshot:{n}",
             "TagList": _tags(t)} for n, t in self.tags.items()]}

    def add_tags_to_resource(self, ResourceName, Tags):  # noqa: N803
        self.added.append((ResourceName, Tags))
        name = ResourceName.rsplit(":", 1)[1]
        self.tags[name].update({t["Key"]: t["Value"] for t in Tags})


def _run(argv, sm=None, rds=None):
    sm, rds = sm or StubSm(), rds or StubRds()
    code = tb.main(argv, clients=lambda region: (sm, rds))
    return code, sm, rds


def test_dry_run_tags_nothing_and_counts(capsys, tmp_path):
    out = tmp_path / "plan.json"
    code, sm, rds = _run(["--json", str(out)])
    text = capsys.readouterr().out
    assert code == 0 and sm.tagged == [] and rds.added == []
    assert "DRY RUN" in text
    assert "secrets: 10 of 11 miss a mandatory tag (4 with no tag) before" in text
    assert "snapshots: 1 of 1 miss a mandatory tag (0 with no tag) before" in text
    assert ACCT not in text and "arn:" not in text
    data = json.loads(out.read_text())
    assert data["after"] is None and data["before"]["secret"]["missing"] == 10
    assert ACCT not in out.read_text()
    assert all(c["SnapshotType"] == "manual" for c in rds.calls)


def test_apply_adds_only_missing_or_invalid_keys(capsys):
    code, sm, rds = _run(["--apply"])
    text = capsys.readouterr().out
    added = {arn.split(":secret:")[1].rsplit("-", 1)[0]: {t["Key"]: t["Value"] for t in tags} for arn, tags in sm.tagged}
    assert added["acp/cms/tenant-one"] == {
        "Environment": "dev", "App": "cis", "Component": "api", "Project": "aa-ecosys", "Owner": "tech-lead",
        "ManagedBy": "manual", "CostCenter": "technology", "DataClassification": "restricted"}
    assert added["aa-cis/dev/e2e-test-sample"]["Component"] == "auth"
    assert added["aa-cis/dev/openai-key"]["App"] == "shared" and added["aa-cis/dev/openai-key"]["Component"] == "llm"
    # Valid values already set stay: ManagedBy = ci, Environment, App are not re-sent.
    assert set(added["aa-cis/dev/sample-vendor"]) == {"Project", "Component", "Owner", "CostCenter", "DataClassification"}
    assert "App" not in added["crm/dev/e2e-test-crm/sample-owner"]
    assert added["crm/dev/e2e-test-crm/sample-owner"]["Component"] == "auth"
    # A value outside the policy list is replaced.
    assert added["aa-ecosys/ops/sample-key"]["Environment"] == "dev"
    assert added["aa-ecosys/ops/sample-key"]["Component"] == "cicd"
    assert added["aa-llm/dev/sample-vendor"]["Component"] == "llm"
    # Skipped: complete, Terraform-managed, AWS-owned, no rule.
    for name in ("booking/dev/database-url", "tripplanner/dev/half-done", "rds!db-example", "unknown/prefix/thing"):
        assert name not in added
    assert "skip  secret   tripplanner/dev/half-done: ManagedBy = terraform" in text
    assert "skip  secret   rds!db-example: owned by the AWS service rds" in text
    assert "skip  secret   unknown/prefix/thing: no naming rule" in text
    snap = {t["Key"]: t["Value"] for t in rds.added[0][1]}
    assert snap["App"] == "shared" and snap["Component"] == "db" and snap["DataClassification"] == "restricted"
    assert rds.tags["manual-snap-1"]["aa:retain"] == "true"
    # The three skipped secrets still miss tags: exit 1, named in the output.
    assert code == 1
    assert "secrets: 10 of 11 miss a mandatory tag (4 with no tag) before; 3 of 11 after" in text
    assert "snapshots: 1 of 1 miss a mandatory tag (0 with no tag) before; 0 of 1 after" in text


def test_apply_exit_zero_when_everything_is_tagged(capsys):
    sm = StubSm()
    sm.pages = [{"SecretList": [_secret("acp/social/tenant-two")]}]
    code, sm, _ = _run(["--apply"], sm=sm)
    assert code == 0 and len(sm.tagged) == 1
    assert "secrets: 1 of 1 miss a mandatory tag (1 with no tag) before; 0 of 1 after" in capsys.readouterr().out


def test_one_failed_tag_call_does_not_stop_the_rest(capsys):
    class Denied(Exception):
        response = {"Error": {"Code": "AccessDeniedException"}}

    sm = StubSm()
    sm.pages = [{"SecretList": [_secret("acp/cms/a"), _secret("acp/cms/b")]}]
    real = sm.tag_resource

    def flaky(SecretId, Tags):  # noqa: N803
        if "acp/cms/a" in SecretId:
            raise Denied()
        real(SecretId=SecretId, Tags=Tags)

    sm.tag_resource = flaky
    code, sm, _ = _run(["--apply"], sm=sm)
    text = capsys.readouterr().out
    assert code == 1 and len(sm.tagged) == 1
    assert "ERROR acp/cms/a: AccessDeniedException" in text


def test_aws_error_is_short_and_exit_two(capsys):
    class Expired(Exception):
        response = {"Error": {"Code": "ExpiredTokenException"}}

    sm = StubSm()

    def boom(**kw):
        raise Expired()

    sm.list_secrets = boom
    code, _, _ = _run([], sm=sm)
    err = capsys.readouterr().err
    assert code == 2 and "ExpiredTokenException" in err and ACCT not in err


def test_bad_environment_is_refused(capsys):
    code, _, _ = _run(["--environment", "qa"])
    assert code == 2 and "not an allowed Environment value" in capsys.readouterr().err


def test_every_rule_value_is_in_the_tag_policy():
    policy = tb.load_policy()
    for _, app, comp in tb.SECRET_RULES:
        assert app in policy.mandatory["App"] and comp in policy.mandatory["Component"]
    for key, value in tb.COMMON.items():
        assert value in policy.mandatory[key]
    assert set(tb.wanted_tags("cis", "api", "dev")) == set(policy.mandatory)
