# S300 lane lops: RDS FreeableMemory alarm back on Dev (capacity review D1; Refs AA-838)

## Decisions

- **Threshold 200 MiB, Average over 3 x 5 minutes**, as approved by the tech lead on 01/12/2026 (root
  `docs/audits/2026-12-01-S300-capacity-review/README.md`, R1 / D1). 200 MiB is also the data standards C4.1 value for
  `db.t4g.small` that AA-832 applied before the S263 diet removed the alarm. `Average` (not `Minimum`) and three
  periods keep one low sample from mailing; November had one hour at 178 MB (30/11), so the alarm would have fired
  about once in the month.
- **Route and severity copy `rds-free-storage-low`**: `local.alert_actions.ticket` for ALARM and OK (state alarm,
  C4.1a), `local.alert_tags.ticket`, `App = shared`, `Component = db`, missing data not breaching (Dev is stopped at
  times). Ticket, not page: a capacity early warning while the database is up (AA-1171 rule).
- **Threshold published in `platform_limits`** (`rds_freeable_memory_bytes_below`), like the other three RDS alarms,
  so the generated alarms page shows it.
- **`Issue = AA-838`** tag: the monthly capacity review (C8) and its follow-ups run under AA-838; no new Linear issue
  was created for D1 (the review says not to without asking the tech lead).

## Changed

- `accounts/aa365/observability_ecosys.tf`: new `aws_cloudwatch_metric_alarm.rds_freeable_memory_low`; the S263 diet
  comment no longer lists FreeableMemory as removed.
- `accounts/aa365/outputs_platform_limits.tf`: one more value in the `alarms` group.
- `tools/terraform/tests/test_s300_rds_freeable_memory.py`: offline guard for the shape above.

## Tradeoffs

- The other option of D1 (keep the C4.1 "removed on Dev" decision and add a 7-day `FreeableMemory` read to the
  weekly C4.3 check, 0 USD) was not chosen: the alarm costs 0.10 USD/month and reports the same day.
- Not re-added: `CPUSurplusCreditsCharged`, `Read/WriteLatency`, `DiskQueueDepth` (still never near a threshold).

## Should know

- Cost: **0.10 USD/month** (one standard alarm metric; acc2 has no CloudWatch free tier).
- C4.1b: change the threshold in the same PR as an instance resize (t4g.medium has 4 GiB).
- Root companion PR: data standards Part C C4.1 row (FreeableMemory back on CloudWatch), changelog. The generated
  `docs/generated/alarms.md` / `inventory.md` refresh themselves after the apply (Docs Gen); the CIS Platform > Alerts
  > Catalogue reads alarms and tags live, so nothing changes in the app.
