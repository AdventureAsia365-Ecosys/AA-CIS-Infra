"""AA-1454 slice 2 (S317): every security alert rule also copies its raw event into one log group.

The session agent reads the alerts section of root tools/session/snapshot.py; it cannot read the alerts mailbox. Each
aa-sec-<env>-* / aa-identity-<env>-* rule of the main region that mails the alerts topic therefore has a second target,
the log group /aws/events/aa-sec-<env>-security-events (accounts/aa365/security_events_log.tf). These offline checks
keep that true:

1. Every such rule (alerts-sns target on a rule named from local.sec_prefix / local.id_prefix, or the Booking KMS rules
   of modules/environment) is listed in local.sec_events_log_rules. A new security rule without its line fails here.
2. The log target carries the raw event (no input transformer) and waits for the resource policy.
3. The SNS targets are untouched: still target id alerts-sns with an input transformer.
4. The log group keeps the security/audit retention and is listed as an exempt store of the backup ceiling registry.
5. The resource policy admits only events of the listed rules (ArnEquals on aws:SourceArn).

Run: python3 -m pytest -p no:cacheprovider -q tools/terraform/tests/test_aa1454_sec_events_log.py
"""
import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
AA365 = ROOT / "accounts" / "aa365"
ENV_MODULE = ROOT / "modules" / "environment"
LOG_TF = (AA365 / "security_events_log.tf").read_text(encoding="utf-8")
STORES = json.loads((ROOT / "tools" / "terraform" / "backup_retention_stores.json").read_text(encoding="utf-8"))

RESOURCE = re.compile(r'^resource "(?P<kind>[a-z0-9_]+)" "(?P<name>[a-z0-9_]+)" \{', re.M)


def _resources(text: str):
    """(kind, name, body) of every top-level resource block of one .tf file."""
    for m in RESOURCE.finditer(text):
        body = text[m.end():]
        end = re.search(r"^\}", body, re.M)
        yield m.group("kind"), m.group("name"), body[: end.start()]


def _resource(text: str, kind: str, name: str) -> str:
    for k, n, body in _resources(text):
        if (k, n) == (kind, name):
            return body
    raise AssertionError(f"{kind}.{name} not found")


def _local_block(text: str, name: str) -> str:
    m = re.search(rf"^  {name} = merge\(\n(?P<body>.*?)^  \)\n", text, re.M | re.S)
    assert m, f"local.{name} not found"
    return m.group("body")


def _security_alert_rules() -> set:
    """Names of the main-region rules named aa-sec-* / aa-identity-* whose alert goes to the alerts topic."""
    rules, targets = {}, {}
    for path in sorted(AA365.glob("*.tf")):
        for kind, name, body in _resources(path.read_text(encoding="utf-8")):
            if kind == "aws_cloudwatch_event_rule":
                rules[name] = body
            elif kind == "aws_cloudwatch_event_target":
                targets[name] = body
    found = set()
    for name, body in targets.items():
        if "provider" in body or 'target_id = "alerts-sns"' not in body:
            continue
        m = re.search(r"aws_cloudwatch_event_rule\.([a-z0-9_]+)", body) or re.search(
            r"rule\s*=\s*each\.value", body)
        rule = m.group(1) if m and m.groups() else name  # for_each over a map of rule names (sec_cloudtrail_rules)
        rule_body = rules.get(rule, "")
        if "local.sec_prefix" in rule_body or "local.id_prefix" in rule_body or name == "sec_cloudtrail_rules":
            found.add(rule if rule in rules else name)
    return found


class EveryRuleIsLoggedTest(unittest.TestCase):
    def setUp(self):
        self.block = _local_block(LOG_TF, "sec_events_log_rules")

    def test_every_alerting_security_rule_is_listed(self):
        missing = sorted(r for r in _security_alert_rules()
                         if f"aws_cloudwatch_event_rule.{r}" not in self.block and r != "sec_cloudtrail_rules")
        self.assertEqual(missing, [], "add these rules to local.sec_events_log_rules (security_events_log.tf)")
        self.assertIn("local.sec_cloudtrail_rules", self.block)

    def test_known_rules_are_found_by_the_scan(self):
        # The scan above must see the rules it is meant to guard (a parser change that finds nothing passes vacuously).
        rules = _security_alert_rules()
        for name in ("sec_access_analyzer_finding", "sec_aws_health", "sec_sso_admin_signin",
                     "identity_workforce_enable_user", "identity_partner_admin_bypass", "rds_instance_event"):
            self.assertIn(name, rules)
        self.assertGreaterEqual(len(rules), 15)

    def test_booking_kms_rules_come_from_the_module(self):
        self.assertIn("module.environment.booking_security_rule_names", self.block)
        outputs = (ENV_MODULE / "outputs.tf").read_text(encoding="utf-8")
        out = re.search(r'output "booking_security_rule_names" \{(?P<b>.*?)^\}', outputs, re.M | re.S)
        self.assertTrue(out)
        for rule in ("booking_kms_key_admin", "booking_kms_foreign_use"):
            self.assertIn(f"aws_cloudwatch_event_rule.{rule}.name", out.group("b"))

    def test_forwarders_and_the_reset_log_are_not_listed(self):
        for name in ("sec_global_forward", "sec_root_forward", "sec_acm_expiry_forward", "rds_dr_forward",
                     "identity_partner_password_reset"):
            self.assertNotIn(name, self.block)


class TargetTest(unittest.TestCase):
    def setUp(self):
        self.target = _resource(LOG_TF, "aws_cloudwatch_event_target", "sec_events_log")

    def test_raw_event_into_the_log_group(self):
        self.assertIn("for_each = local.sec_events_log_rules", self.target)
        self.assertIn("arn       = aws_cloudwatch_log_group.sec_events.arn", self.target)
        self.assertIn('target_id = "security-events-log"', self.target)
        self.assertNotIn("input_transformer", self.target)
        self.assertNotIn("role_arn", self.target)
        self.assertIn("depends_on = [aws_cloudwatch_log_resource_policy.sec_events]", self.target)

    def test_sns_targets_unchanged(self):
        sec = (AA365 / "security_baseline.tf").read_text(encoding="utf-8")
        body = _resource(sec, "aws_cloudwatch_event_target", "sec_cloudtrail_rules")
        self.assertIn('target_id = "alerts-sns"', body)
        self.assertIn("arn       = aws_sns_topic.alerts.arn", body)
        self.assertIn("input_transformer", body)


class LogGroupTest(unittest.TestCase):
    def test_retention_and_registry(self):
        group = _resource(LOG_TF, "aws_cloudwatch_log_group", "sec_events")
        self.assertIn("name              = local.sec_events_log_group", group)
        self.assertRegex(group, r"retention_in_days = 365\b")
        self.assertNotIn("kms_key_id", group)
        self.assertIn('sec_events_log_group = "/aws/events/${local.sec_prefix}-security-events"', LOG_TF)
        exempt = {e["store"]: e for e in STORES["exempt"]}
        self.assertIn("/aws/events/aa-sec-dev-security-events", exempt)
        self.assertEqual(exempt["/aws/events/aa-sec-dev-security-events"]["days"], 365)

    def test_resource_policy_admits_only_the_listed_rules(self):
        doc = _resource(LOG_TF, "aws_cloudwatch_log_resource_policy", "sec_events")
        self.assertIn('policy_name     = "${local.sec_prefix}-security-events"', doc)
        data = re.search(r'^data "aws_iam_policy_document" "sec_events_logs" \{(?P<b>.*?)^\}', LOG_TF, re.M | re.S)
        self.assertTrue(data)
        body = data.group("b")
        self.assertIn('"events.amazonaws.com"', body)
        self.assertIn('test     = "ArnEquals"', body)
        self.assertIn('variable = "aws:SourceArn"', body)
        self.assertIn("values(local.sec_events_log_rules)", body)
        self.assertIn('["logs:CreateLogStream", "logs:PutLogEvents"]', body)


if __name__ == "__main__":
    unittest.main()
