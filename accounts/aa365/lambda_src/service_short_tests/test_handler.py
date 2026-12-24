"""AA-1481: unit tests for the service-short publisher (lambda_src/service_short). No AWS access.

Run from accounts/aa365 (stdlib unittest, no pytest needed):

    python3 -B -m unittest discover -s lambda_src/service_short_tests -v

Kept outside lambda_src/service_short/ so archive_file never packages the tests.
"""

from __future__ import annotations

import contextlib
import io
import os
import sys
import unittest

sys.dont_write_bytecode = True  # keep __pycache__ out of the archive_file source dir
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "service_short"))

import handler as h  # noqa: E402


def _env(*names):
    return {
        "CLUSTER_NAME": "demo-cluster",
        "SERVICE_NAMES": ",".join(names),
        "METRIC_NAMESPACE": "Demo/Services",
        "METRIC_NAME": "ServiceShort",
    }


class _Ecs:
    def __init__(self, counts, failures=None):
        self.counts, self.failures, self.calls = counts, failures or {}, []

    def describe_services(self, cluster, services):
        self.calls.append(list(services))
        return {
            "services": [
                {"serviceName": n, "desiredCount": self.counts[n][0], "runningCount": self.counts[n][1]}
                for n in services
                if n in self.counts
            ],
            "failures": [
                {"arn": f"arn:aws:ecs:us-west-1:111122223333:service/{cluster}/{n}", "reason": self.failures[n]}
                for n in services
                if n in self.failures
            ],
        }


class _Cw:
    def __init__(self, error=None):
        self.calls, self.error = [], error

    def put_metric_data(self, **kw):
        if self.error:
            raise self.error
        self.calls.append(kw)

    def values(self):
        return {d["Dimensions"][1]["Value"]: d["Value"] for c in self.calls for d in c["MetricData"]}


def _run(ecs, cw, *names):
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        result = h.run(ecs, cw, _env(*names))
    return result, out.getvalue()


class ServiceShortTest(unittest.TestCase):
    def test_value_per_state(self):
        cases = [
            ("healthy", 1, 1, 0.0),
            ("rolling deploy, old and new task", 1, 2, 0.0),
            ("crashed", 1, 0, 1.0),
            ("one of two missing", 2, 1, 1.0),
            ("scaled to zero", 0, 0, 1.0),
            ("scaled to zero, last task draining", 0, 1, 1.0),
        ]
        for label, desired, running, want in cases:
            with self.subTest(label):
                cw = _Cw()
                _run(_Ecs({"svc-a": (desired, running)}), cw, "svc-a")
                self.assertEqual(cw.values(), {"svc-a": want})

    def test_every_service_in_one_call_with_its_dimensions(self):
        cw = _Cw()
        result, log = _run(_Ecs({"svc-a": (1, 1), "svc-b": (0, 0)}), cw, "svc-a", "svc-b")
        self.assertEqual(len(cw.calls), 1)
        self.assertEqual(cw.calls[0]["Namespace"], "Demo/Services")
        self.assertEqual(cw.values(), {"svc-a": 0.0, "svc-b": 1.0})
        self.assertEqual(cw.calls[0]["MetricData"][0]["Dimensions"][0], {"Name": "ClusterName", "Value": "demo-cluster"})
        self.assertEqual(result, {"published": 2, "short": ["svc-b"]})
        self.assertIn('"svc-b"', log)
        self.assertNotIn('"svc-a"', log)

    def test_quiet_while_healthy(self):
        _result, log = _run(_Ecs({"svc-a": (1, 1)}), _Cw(), "svc-a")
        self.assertEqual(log, "")

    def test_missing_service_is_short(self):
        cw = _Cw()
        _run(_Ecs({"svc-a": (1, 1)}, {"svc-gone": "MISSING"}), cw, "svc-a", "svc-gone")
        self.assertEqual(cw.values(), {"svc-a": 0.0, "svc-gone": 1.0})

    def test_other_failure_or_no_answer_publishes_nothing(self):
        for failures in ({"svc-b": "ACCESS_DENIED"}, {}):
            with self.subTest(failures=failures):
                cw = _Cw()
                with self.assertRaises(RuntimeError):
                    _run(_Ecs({"svc-a": (1, 1)}, failures), cw, "svc-a", "svc-b")
                self.assertEqual(cw.calls, [])

    def test_publish_error_and_empty_list_raise(self):
        with self.assertRaises(ValueError):
            _run(_Ecs({"svc-a": (1, 1)}), _Cw(ValueError("throttled")), "svc-a")
        with self.assertRaises(RuntimeError):
            _run(_Ecs({}), _Cw())

    def test_more_than_ten_services_are_read_in_batches(self):
        names = [f"svc-{i:02d}" for i in range(12)]
        ecs, cw = _Ecs({n: (1, 1) for n in names}), _Cw()
        _run(ecs, cw, *names)
        self.assertEqual([len(c) for c in ecs.calls], [10, 2])
        self.assertEqual(len(cw.values()), 12)


if __name__ == "__main__":
    unittest.main()
