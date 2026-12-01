"""S300 capacity review D1: the RDS FreeableMemory alarm is back on Dev (accounts/aa365/observability_ecosys.tf).

Guards: 200 MiB (the data standards C4.1 value for db.t4g.small), average over 3 x 5 minutes, missing data not
breaching (C4.1a: Dev is stopped at times), ticket severity on the same topic as rds-free-storage-low with ALARM and OK
e-mails, App/Component tags, and the threshold published read-only in output platform_limits.

Run: python3 -m pytest -q tools/terraform/tests/test_s300_rds_freeable_memory.py
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
AA365 = ROOT / "accounts" / "aa365"
OBS = (AA365 / "observability_ecosys.tf").read_text(encoding="utf-8")
LIMITS = (AA365 / "outputs_platform_limits.tf").read_text(encoding="utf-8")


def _resource(text: str, kind: str, name: str) -> str:
    m = re.search(rf'^resource "{kind}" "{name}" \{{', text, re.M)
    assert m, f"{kind}.{name} not found"
    body = text[m.end():]
    end = re.search(r"^\}", body, re.M)
    return body[: end.start()]


class RdsFreeableMemoryAlarmTest(unittest.TestCase):
    def setUp(self):
        self.alarm = _resource(OBS, "aws_cloudwatch_metric_alarm", "rds_freeable_memory_low")
        self.storage = _resource(OBS, "aws_cloudwatch_metric_alarm", "rds_free_storage_low")

    def test_metric_and_threshold(self):
        self.assertIn('namespace           = "AWS/RDS"', self.alarm)
        self.assertIn('metric_name         = "FreeableMemory"', self.alarm)
        self.assertIn("dimensions          = { DBInstanceIdentifier = module.rds.db_identifier }", self.alarm)
        self.assertIn('statistic           = "Average"', self.alarm)
        self.assertIn("period              = 300", self.alarm)
        self.assertIn("evaluation_periods  = 3", self.alarm)
        self.assertNotIn("datapoints_to_alarm", self.alarm)
        self.assertIn('comparison_operator = "LessThanThreshold"', self.alarm)
        self.assertIn("threshold           = 200 * 1048576", self.alarm)
        self.assertIn('treat_missing_data  = "notBreaching"', self.alarm)

    def test_same_route_as_the_storage_alarm(self):
        for line in ("alarm_actions       = local.alert_actions.ticket", "ok_actions          = local.alert_actions.ticket"):
            self.assertIn(line, self.storage)
            self.assertIn(line, self.alarm)
        self.assertIn("local.alert_tags.ticket", self.alarm)

    def test_tags(self):
        self.assertIn('App = "shared"', self.alarm)
        self.assertIn('{ Component = "db" }', self.alarm)

    def test_published_in_platform_limits(self):
        self.assertIn(
            "rds_freeable_memory_bytes_below = aws_cloudwatch_metric_alarm.rds_freeable_memory_low.threshold", LIMITS)


if __name__ == "__main__":
    unittest.main()
