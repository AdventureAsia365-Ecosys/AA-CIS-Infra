"""AA-1481: publish one 0/1 "service short" CloudWatch datapoint per ECS service, every minute.

Runs every minute (EventBridge Scheduler, service_short.tf). Stdlib + the runtime's bundled boto3.

ServiceShort = 1 when the service is out or under strength, else 0:
  - running < desired: tasks are missing;
  - running < 1: nothing serves, whatever desired says. A scale to 0 makes running - desired read 0 (healthy) in exactly
    the case that must alarm;
  - desired < 1: the service is being taken down. ECS counts the last task as running while its target drains (the CIS
    api target group keeps the 300 s default), so waiting for running = 0 alone would lose those minutes;
  - ECS does not know the service (deleted or renamed): nothing serves.

The datapoint is sent for every service on every run, also at zero tasks: the alarms never depend on missing data.
Fail loud: if ECS or CloudWatch refuses, the run raises and publishes nothing (never a guessed 0 or 1). The silence is
what the "publisher silent" alarm in service_short.tf watches.

Env: CLUSTER_NAME, SERVICE_NAMES (comma separated), METRIC_NAMESPACE, METRIC_NAME.
"""

from __future__ import annotations

import json
import os

DESCRIBE_MAX = 10  # ecs:DescribeServices accepts at most 10 services per call (API limit, not a setting)


def _client(name: str):
    import boto3  # bundled with the Lambda runtime; imported here so the unit tests need no boto3
    from botocore.config import Config

    # Must fit in the function timeout: a slow call is retried once here, then by the next minute's run.
    return boto3.client(name, config=Config(connect_timeout=3, read_timeout=5, retries={"total_max_attempts": 2}))


def is_short(desired: int, running: int) -> bool:
    return desired < 1 or running < desired


def read_services(ecs, cluster: str, names: list[str]) -> dict[str, tuple[int, int]]:
    """(desired, running) per service name; a service ECS reports MISSING counts as (0, 0)."""
    counts: dict[str, tuple[int, int]] = {}
    for i in range(0, len(names), DESCRIBE_MAX):
        resp = ecs.describe_services(cluster=cluster, services=names[i : i + DESCRIBE_MAX])
        for svc in resp.get("services", []):
            counts[svc["serviceName"]] = (int(svc["desiredCount"]), int(svc["runningCount"]))
        for failure in resp.get("failures", []):
            if failure.get("reason") != "MISSING":
                raise RuntimeError(f"ecs:DescribeServices failure: {failure.get('reason')}")
            counts[failure["arn"].rsplit("/", 1)[-1]] = (0, 0)
    absent = [n for n in names if n not in counts]
    if absent:
        raise RuntimeError(f"ecs:DescribeServices did not answer for: {', '.join(absent)}")
    return counts


def run(ecs, cloudwatch, env) -> dict:
    cluster = env["CLUSTER_NAME"]
    names = [n.strip() for n in env["SERVICE_NAMES"].split(",") if n.strip()]
    if not names:
        raise RuntimeError("SERVICE_NAMES is empty")
    counts = read_services(ecs, cluster, names)
    short = [n for n in names if is_short(*counts[n])]
    # One call for all services: they are published together or not at all.
    cloudwatch.put_metric_data(
        Namespace=env["METRIC_NAMESPACE"],
        MetricData=[
            {
                "MetricName": env["METRIC_NAME"],
                "Dimensions": [
                    {"Name": "ClusterName", "Value": cluster},
                    {"Name": "ServiceName", "Value": n},
                ],
                "Value": 1.0 if n in short else 0.0,
                "Unit": "Count",
            }
            for n in names
        ],
    )
    if short:  # quiet while healthy: 43,000 runs a month
        print(json.dumps({"event": "service_short", "services": {n: dict(zip(("desired", "running"), counts[n])) for n in short}}))
    return {"published": len(names), "short": short}


def handler(event, context):
    return run(_client("ecs"), _client("cloudwatch"), os.environ)
