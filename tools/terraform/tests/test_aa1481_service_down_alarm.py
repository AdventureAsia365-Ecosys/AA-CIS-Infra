"""AA-1481 (S321 CIS-down game day, finding F-1): offline guards for the service-down alarms.

The game day scaled the CIS api to 0 for 9 minutes and no alarm fired: every no-healthy-task / no-healthy-target alarm
read AWS/ApplicationELB HealthyHostCount with treat_missing_data = notBreaching, and a target group with no registered
target publishes no datapoint at all. The fix:

1. One Terraform variable, var.service_down_alarm (accounts/aa365 alert_severity.tf), holds the window (period_s x
   evaluation_periods, default 60 s x 3 = 3 minutes since F-4) and the missing-data rule of the API group (CIS, Booking,
   AA-Partner api) and of the web group (AA-Partner web, CIS / Booking staff admin, TripPlanner web). Both default to
   "breaching": Dev ECS stays running.
2. Every HealthyHostCount alarm reads it (no literal period, evaluation_periods or treat_missing_data), and still
   notifies the alerts and the page topic on ALARM and OK (page severity since AA-1110).
3. F-4 (game day repeat, 11 min 54 s to ALARM): the default sliding window queries a range wider than the window and
   keeps evaluating the last healthy datapoints of a stopped series. var.service_down_alarm.wall_clock_window (default
   false since S321: CloudWatch did not keep the window) gives every alarm a wall clock evaluation window, which reads exactly the last evaluation_periods completed
   periods, so the alarm fires about 4 minutes after the last healthy minute. No new metric, no Container Insights.
4. The CIS api 5xx rate alarm keeps notBreaching (it cannot see an outage: no target 5xx at zero tasks, and an idle
   window is missing data too) and says why next to the resource.

Run: python3 -m pytest -q tools/terraform/tests/test_aa1481_service_down_alarm.py
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
AA365 = ROOT / "accounts" / "aa365"
ENV = ROOT / "modules" / "environment"

SEVERITY = (AA365 / "alert_severity.tf").read_text(encoding="utf-8")
OBS = (AA365 / "observability_ecosys.tf").read_text(encoding="utf-8")
ENV_CALL = (AA365 / "environment.tf").read_text(encoding="utf-8")
INPUTS = (ENV / "crm_inputs.tf").read_text(encoding="utf-8")

# (file, resource name, group): the six service-down alarms.
ALARMS = [
    (AA365 / "observability_ecosys.tf", "cis_api_no_healthy_task", "api"),
    (AA365 / "observability_ecosys.tf", "booking_no_healthy_task", "api"),
    (ENV / "crm_app.tf", "crm_no_healthy_task", "api"),
    (ENV / "crm_web.tf", "crm_web_no_healthy_task", "web"),
    (ENV / "staff_web.tf", "staff_web_no_healthy_target", "web"),
    (ENV / "tripplanner_web.tf", "tripplanner_web_no_healthy_target", "web"),
]


def _block(text: str, head: str) -> str:
    m = re.search(rf"^{head} \{{", text, re.M)
    assert m, f"{head} not found"
    body = text[m.end():]
    end = re.search(r"^\}", body, re.M)
    return body[: end.start()]


def _resource(text: str, kind: str, name: str) -> str:
    return _block(text, f'resource "{kind}" "{name}"')


class ServiceDownVariableTest(unittest.TestCase):
    def setUp(self):
        self.var = _block(SEVERITY, 'variable "service_down_alarm"')

    def test_defaults_breach_for_both_groups_in_three_minutes_wall_clock_off(self):
        default = self.var[self.var.index("  default = {") : self.var.index("  validation {")]
        self.assertRegex(default, r'api_missing_data\s*=\s*"breaching"')
        self.assertRegex(default, r'web_missing_data\s*=\s*"breaching"')
        self.assertRegex(default, r"period_s\s*=\s*60\b")
        self.assertRegex(default, r"evaluation_periods\s*=\s*3\b")
        self.assertRegex(default, r"wall_clock_window\s*=\s*false\b")
        # Target (AA-1481 F-4): ALARM within 5 minutes = window + about 1 minute of metric and evaluation delay.
        period = int(re.search(r"period_s\s*=\s*(\d+)", default).group(1))
        periods = int(re.search(r"evaluation_periods\s*=\s*(\d+)", default).group(1))
        self.assertLessEqual(period * periods + 60, 300)

    def test_wall_clock_window_is_a_typed_field(self):
        self.assertRegex(self.var, r"wall_clock_window\s*=\s*bool")
        # A wall clock window accepts a 60 s or 300 s period only: the validation keeps period_s to those two.
        self.assertIn("contains([60, 300], var.service_down_alarm.period_s)", self.var)

    def test_validation_names_the_allowed_values(self):
        self.assertIn("validation {", self.var)
        for value in ('"breaching"', '"notBreaching"', '"ignore"', '"missing"'):
            self.assertIn(value, self.var)

    def test_module_receives_the_variable(self):
        self.assertRegex(ENV_CALL, r"service_down_alarm\s*=\s*var\.service_down_alarm")
        module_var = _block(INPUTS, 'variable "service_down_alarm"')
        for field in ("period_s", "evaluation_periods", "api_missing_data", "web_missing_data", "wall_clock_window"):
            self.assertIn(field, module_var)
        # The module declares no default: the root value is the one setting.
        self.assertNotIn("default", module_var)


class ServiceDownAlarmsTest(unittest.TestCase):
    def test_each_alarm_reads_the_variable(self):
        for path, name, group in ALARMS:
            with self.subTest(alarm=name):
                body = _resource(path.read_text(encoding="utf-8"), "aws_cloudwatch_metric_alarm", name)
                self.assertIn('metric_name         = "HealthyHostCount"', body)
                self.assertIn('comparison_operator = "LessThanThreshold"', body)
                self.assertIn(f"treat_missing_data  = var.service_down_alarm.{group}_missing_data", body)
                self.assertIn("period              = var.service_down_alarm.period_s", body)
                self.assertIn("evaluation_periods  = var.service_down_alarm.evaluation_periods", body)
                self.assertNotIn("notBreaching", body)
                self.assertNotIn("for 5 minutes", body)
                self.assertRegex(
                    body,
                    r'dynamic "evaluation_window" \{[^\n]*\n\s*for_each = var\.service_down_alarm\.wall_clock_window \? \[1\] : \[\]'
                    r"\n\s*content \{\n\s*wall_clock_window \{\}",
                )

    def test_each_alarm_notifies_the_alerts_topic_on_alarm_and_ok(self):
        for path, name, _group in ALARMS:
            with self.subTest(alarm=name):
                body = _resource(path.read_text(encoding="utf-8"), "aws_cloudwatch_metric_alarm", name)
                self.assertRegex(body, r"alarm_actions\s*=\s*local\.alert_actions\.page")
                self.assertRegex(body, r"ok_actions\s*=\s*local\.alert_actions\.page")
                self.assertRegex(body, r"alert_tags\.page\b")
        # page = both topics, in the root and in the module.
        self.assertRegex(SEVERITY, r"page\s*=\s*\[aws_sns_topic\.alerts\.arn, aws_sns_topic\.page\.arn\]")
        self.assertRegex(INPUTS, r"page\s*=\s*\[var\.alerts_topic_arn, var\.page_topic_arn\]")
        self.assertRegex(ENV_CALL, r"alerts_topic_arn\s*=\s*aws_sns_topic\.alerts\.arn")

    def test_no_healthy_host_alarm_outside_the_list(self):
        # A new HealthyHostCount alarm copied from the old shape (literal notBreaching) would hide an outage again.
        listed = {name for _p, name, _g in ALARMS}
        for path in list(AA365.glob("*.tf")) + list(ENV.glob("*.tf")):
            text = path.read_text(encoding="utf-8")
            for m in re.finditer(r'^resource "aws_cloudwatch_metric_alarm" "([a-z0-9_]+)" \{', text, re.M):
                body = _resource(text, "aws_cloudwatch_metric_alarm", m.group(1))
                if '"HealthyHostCount"' in body:
                    with self.subTest(alarm=f"{path.name}:{m.group(1)}"):
                        self.assertIn(m.group(1), listed)


class Cis5xxRateAlarmTest(unittest.TestCase):
    def test_missing_data_stays_not_breaching_and_says_why(self):
        body = _resource(SEVERITY, "aws_cloudwatch_metric_alarm", "cis_api_5xx_rate")
        self.assertIn('treat_missing_data  = "notBreaching"', body)
        head = SEVERITY[: SEVERITY.index('resource "aws_cloudwatch_metric_alarm" "cis_api_5xx_rate"')]
        self.assertIn("AA-1481", head[-1200:])


if __name__ == "__main__":
    unittest.main()
