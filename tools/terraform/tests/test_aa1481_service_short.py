"""AA-1481 (S322): offline guards for the running-vs-desired service alarms (accounts/aa365/service_short.tf).

The value rule itself is tested next to the handler (lambda_src/service_short_tests). Here: every service with a
HealthyHostCount service-down alarm is watched, the alarms reach the alerts topic on ALARM and OK within the 5-minute
target, a silent publisher alarms, and the function can only read the watched services and write its own namespace.

Run: python3 -m pytest -q tools/terraform/tests/test_aa1481_service_short.py
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

AA365 = Path(__file__).resolve().parents[3] / "accounts" / "aa365"
TF = (AA365 / "service_short.tf").read_text(encoding="utf-8")


def _block(header: str) -> str:
    start = TF.index(header)
    return re.sub(r"[ \t]+", " ", TF[start : TF.index("\n}\n", start)])


def _default(field: str) -> str:
    body = _block('variable "service_short"')
    return re.search(rf"{field} = (.+)", body[body.index("default = {") :]).group(1).strip('"')


class ServiceShortTest(unittest.TestCase):
    def test_watches_the_seven_services_of_the_service_down_alarms(self):
        names = re.findall(r"\{ name = (module\.\S+),", TF)
        self.assertEqual(
            sorted(names),
            sorted(
                [
                    "module.ecs.service_name",
                    'module.environment.staff_web_ecs_service_names["cis"]',
                    'module.environment.staff_web_ecs_service_names["booking"]',
                    "module.environment.booking_ecs_service_name",
                    "module.environment.crm_ecs_service_name",
                    "module.environment.crm_web_ecs_service_name",
                    "module.environment.tripplanner_web_ecs_service_name",
                ]
            ),
        )

    def test_alarm_fits_the_five_minute_target(self):
        self.assertEqual(_default("schedule_expression"), "rate(1 minute)")
        # one minute to the first short sample + the window; the rest of the 5 minutes is evaluation delay
        self.assertLess(60 + int(_default("alarm_period_s")) * (int(_default("alarm_periods")) - 1), 300 - 60)

    def test_service_alarms(self):
        body = _block('resource "aws_cloudwatch_metric_alarm" "service_short"')
        for line in (
            "for_each = local.service_short_services",
            'statistic = "Maximum"',
            "period = var.service_short.alarm_period_s",
            "evaluation_periods = var.service_short.alarm_periods",
            'comparison_operator = "GreaterThanOrEqualToThreshold"',
            'treat_missing_data = "ignore"',
            "alarm_actions = local.alert_actions.ticket",
            "ok_actions = local.alert_actions.ticket",
        ):
            self.assertIn(line, body)

    def test_silent_publisher_alarms(self):
        body = _block('resource "aws_cloudwatch_metric_alarm" "service_short_silent"')
        for line in (
            'statistic = "SampleCount"',
            'comparison_operator = "LessThanThreshold"',
            'treat_missing_data = "breaching"',
            "alarm_actions = local.alert_actions.ticket",
        ):
            self.assertIn(line, body)

    def test_metric_name_and_namespace_come_from_one_place(self):
        for name in ("service_short", "service_short_silent"):
            body = _block(f'resource "aws_cloudwatch_metric_alarm" "{name}"')
            self.assertIn("namespace = var.service_short.namespace", body)
            self.assertIn("metric_name = local.service_short_metric_name", body)
        fn = _block('resource "aws_lambda_function" "service_short"')
        self.assertIn("METRIC_NAMESPACE = var.service_short.namespace", fn)
        self.assertIn("METRIC_NAME = local.service_short_metric_name", fn)

    def test_least_privilege(self):
        body = _block('resource "aws_iam_role_policy" "service_short_perms"')
        actions = set(re.findall(r'"((?:ecs|cloudwatch|logs|iam|sns):[A-Z*][A-Za-z*]*)"', body))
        self.assertEqual(
            actions,
            {"ecs:DescribeServices", "cloudwatch:PutMetricData", "logs:CreateLogStream", "logs:PutLogEvents"},
        )
        self.assertIn('"cloudwatch:namespace" = var.service_short.namespace', body)
        self.assertEqual(body.count('Resource = "*"'), 1)  # PutMetricData only
        for role in ("exec", "scheduler"):
            self.assertIn(
                "permissions_boundary = aws_iam_policy.workload_boundary.arn",
                _block(f'resource "aws_iam_role" "service_short_{role}"'),
            )


if __name__ == "__main__":
    unittest.main()
