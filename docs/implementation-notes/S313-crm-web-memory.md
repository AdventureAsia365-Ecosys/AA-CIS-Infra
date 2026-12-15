# S313 — CRM web task memory (aa-crm-dev-web OOM kills)

No Linear issue: none is open for CRM web memory (searched 15/12/2026), so the commit has no `Refs` line.

## Why

Read-only diagnosis on 15/12/2026 of ECS service `aa-crm-dev-web` (AA-Partner `web/`, Next.js 16 standalone):

- Task 256 CPU / 512 MiB, ARM64, FARGATE_SPOT. Container `web` had no `NODE_OPTIONS`.
- 4 cgroup OOM kills (exit 137): 08/12 07:25, 08/12 14:19, 10/12 20:36 and 15/12 07:25 (+07). Each came when the E2E
  Dev suite ran right after a web deploy.
- MemoryUtilization climbed from 36 % to 88 % and more during the E2E run and did not come back down.

## Decisions

- **Task memory 512 -> 1024 MiB**, CPU unchanged (256). Fargate allows 512, 1024 or 2048 MiB at 0.25 vCPU.
- **`NODE_OPTIONS=--max-old-space-size=640`** in `local.crm_web_env`. The cap makes V8 collect garbage hard before it
  reaches the cgroup limit. The rest of the 1024 MiB (about 380 MiB) is for code, buffers and native memory, plus the
  tmpfs mounts when the read-only root switch is on (`/tmp` 32 MiB + `/app/.next/cache` 64 MiB count against task
  memory). The variable goes at the end of the list with its own comment, like the other entries. The list is grouped
  by issue, not sorted.
- **Alarm `aa-crm-dev-web-memory-high`**: `AWS/ECS` `MemoryUtilization`, dimensions ClusterName + ServiceName,
  Maximum >= 85 % in 2 x 5 minutes, missing data not breaching (desired 0 stays quiet), severity ticket, ALARM and OK
  mails, runbook key `incident` (the generic one: no playbook covers memory). This follows the existing ECS service
  metric alarm (CIS worker liveness, `accounts/aa365/alert_severity.tf`) and the crm_web no-healthy-task alarm (tags,
  `local.alert_actions.ticket`). ECS publishes the service metric every minute for free, with no Container Insights.
- **Guard test** `tools/terraform/tests/test_s313_crm_web_memory.py`: memory 1024 at CPU 256, a heap cap that leaves
  at least 256 MiB, and the alarm's metric, threshold and route.

## Changed

- `modules/environment/crm_web.tf`: header (size, alarms, cost), env, task memory, new alarm.
- `tools/terraform/tests/test_s313_crm_web_memory.py` (new).
- No other place pins this size. Checked: module variables (none for the web), `CONTEXT.md`, root
  `docs/architecture/data-standards/03-scaling.md` C7.3 (the CRM web row gives task counts, not a size), the
  finops tools, and the AA-Partner deploy workflow (it copies the family's latest revision and does not set
  cpu/memory). The AA-Partner `web/Dockerfile` sets `--max-old-space-size=1536` for `npm run build` only, so there is
  no runtime conflict. Root `docs/generated/` (alarms, inventory, env-config) is regenerated from live state by
  `docs-gen.yml` after the apply; never edit it by hand. Older implementation notes (AA-979, AA-911) say 0.5 GB:
  they are history and are left unchanged.

## Cost (us-west-1, D-19)

Source: AWS Price List API (`aws pricing get-products --service-code AmazonECS`, regionCode us-west-1, read
15/12/2026): Fargate ARM memory 0.00409 USD per GB-hour and ARM vCPU 0.03725 USD per vCPU-hour, on demand. The Price
List API has no Fargate Spot entries. The Fargate pricing page (aws.amazon.com/fargate/pricing, found through the AWS
Knowledge MCP) says only "up to a 70% discount" and loads the live Spot table with a script.

| | Monthly delta (730 h, desired 1) |
|---|---|
| +0.5 GB on demand | 0.5 x 0.00409 x 730 = **+1.49 USD** |
| +0.5 GB FARGATE_SPOT (at 70 % off) | about **+0.45 USD** (up to about +0.75 at 50 % off) |
| Memory alarm (1 standard alarm metric) | +0.10 USD |

Compute at desired 1: on demand 8.29 -> 9.78 USD/month; Spot about 2.5 -> 2.9 USD/month. At desired 0 nothing changes
except the alarm.

## Tradeoffs

- 1024 MiB at 0.25 vCPU fixes the kill, but it does not prove there is no leak. If memory still climbs and stays
  high, the cap turns a cgroup kill into a V8 "heap out of memory" crash at about 640 MiB, which is still a restart.
  In that case the alarm fires first and the next step is a heap profile in AA-Partner (for example the Next.js
  fetch/data cache or an unbounded module-level map), not more memory.
- Spot is kept: the web is stateless and an interruption costs about 40 s of 503 on Dev.

## Should know

- **Order:** the service ignores `task_definition`, so the Terraform apply only registers a new revision. The running
  task gets 1024 MiB and `NODE_OPTIONS` at the **next AA-Partner Deploy Web Dev**, which copies the family's latest
  revision. To take effect without a code change, run the deploy workflow again after the apply.
- The plan should show: `aws_ecs_task_definition.crm_web` replaced (memory and env; a new revision, the old one is
  deregistered), `aws_cloudwatch_metric_alarm.crm_web_memory_high` created, and nothing destroyed besides the old task
  definition revision.
- Verify after the deploy: `describe-task-definition` shows memory 1024 and NODE_OPTIONS; run the E2E Dev suite once
  right after a deploy and check that MemoryUtilization stays below 85 % and there is no new exit 137 in the service
  events.
