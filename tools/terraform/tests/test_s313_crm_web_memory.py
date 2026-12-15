"""S313: the AA-Partner CRM web task is no longer OOM-killed under the E2E Dev suite (modules/environment/crm_web.tf).

Guards: the task has 1024 MiB at 256 CPU (a valid Fargate pair), the container gets an explicit V8 heap cap
(NODE_OPTIONS --max-old-space-size) that leaves at least 256 MiB of the task for everything outside the V8 old space,
and a ticket alarm on AWS/ECS MemoryUtilization (Maximum >= 85 % in 2 x 5 minutes, missing data not breaching) warns
before the next OOM kill.

Run: python3 -m pytest -q tools/terraform/tests/test_s313_crm_web_memory.py
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
WEB = (ROOT / "modules" / "environment" / "crm_web.tf").read_text(encoding="utf-8")


def _resource(text: str, kind: str, name: str) -> str:
    m = re.search(rf'^resource "{kind}" "{name}" \{{', text, re.M)
    assert m, f"{kind}.{name} not found"
    body = text[m.end():]
    end = re.search(r"^\}", body, re.M)
    return body[: end.start()]


class CrmWebTaskMemoryTest(unittest.TestCase):
    def setUp(self):
        self.td = _resource(WEB, "aws_ecs_task_definition", "crm_web")

    def task_memory(self) -> int:
        m = re.search(r'^\s*memory\s+= "(\d+)"', self.td, re.M)
        self.assertIsNotNone(m)
        return int(m.group(1))

    def test_cpu_and_memory(self):
        self.assertRegex(self.td, r'(?m)^\s*cpu\s+= "256"$')
        # Fargate 0.25 vCPU allows 512, 1024 or 2048 MiB.
        self.assertEqual(self.task_memory(), 1024)

    def test_heap_cap_fits_the_task(self):
        m = re.search(r'\{ name = "NODE_OPTIONS", value = "--max-old-space-size=(\d+)" \}', WEB)
        self.assertIsNotNone(m, "crm_web_env must set NODE_OPTIONS --max-old-space-size")
        heap = int(m.group(1))
        self.assertGreaterEqual(self.task_memory() - heap, 256)
        self.assertIn("environment  = local.crm_web_env", self.td)


class CrmWebMemoryAlarmTest(unittest.TestCase):
    def setUp(self):
        self.alarm = _resource(WEB, "aws_cloudwatch_metric_alarm", "crm_web_memory_high")

    def test_metric_and_threshold(self):
        self.assertIn('namespace           = "AWS/ECS"', self.alarm)
        self.assertIn('metric_name         = "MemoryUtilization"', self.alarm)
        self.assertIn(
            "dimensions          = { ClusterName = var.ecs_cluster_name, ServiceName = aws_ecs_service.crm_web.name }",
            self.alarm)
        self.assertIn('statistic           = "Maximum"', self.alarm)
        self.assertIn("period              = 300", self.alarm)
        self.assertIn("evaluation_periods  = 2", self.alarm)
        self.assertIn('comparison_operator = "GreaterThanOrEqualToThreshold"', self.alarm)
        self.assertIn("threshold           = 85", self.alarm)
        self.assertIn('treat_missing_data  = "notBreaching"', self.alarm)

    def test_ticket_route_and_tags(self):
        self.assertIn("alarm_actions       = local.alert_actions.ticket", self.alarm)
        self.assertIn("ok_actions          = local.alert_actions.ticket", self.alarm)
        self.assertIn("var.alert_tags.ticket", self.alarm)
        self.assertIn('{ App = "crm" }', self.alarm)
        self.assertIn('{ Component = "web" }', self.alarm)
        self.assertIn("var.runbook_suffix.", self.alarm)


if __name__ == "__main__":
    unittest.main()
