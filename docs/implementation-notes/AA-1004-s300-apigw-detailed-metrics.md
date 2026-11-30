# AA-1004 (S300) — CIS API Gateway detailed metrics off, cost notes corrected

Source: S299 acc2 cost history (root repo `docs/audits/2026-11-30-S299-acc2-cost-history/README.md`, sections 4.3,
4.5, 4.8, 8).

## Decisions
- New module variable `enable_detailed_metrics` (default `false`) drives `metrics_enabled` on the `*/*` stage defaults
  and on the optional `/content` GET override. Before, both followed `enable_execution_logging`, which the account root
  sets to `true` for AA-272, so detailed metrics were on by accident of sharing a flag.
- Execution logging (INFO) stays on; only the per resource-method metrics go.
- The account root sets `enable_detailed_metrics = false` explicitly so the choice is visible next to the logging flag.
- A variable rather than a hard `false`: a short per-method diagnosis can switch it on in one reviewed line.

## Changed
- `modules/api_gateway/main.tf`, `variables.tf`, `accounts/aa365/main.tf`.
- Cost comments corrected (no behaviour change): `.github/workflows/image-scan.yml` (no data-transfer-out free tier on
  this account, ~2 USD/month), `modules/ecs/main.tf` ECR lifecycle (measured 27–48 GB, not ~13 GB),
  `modules/rds/main.tf` backup retention (the "under 1 USD a month" estimate was wrong: ~3.9 USD/month for the 7 extra
  days), `docs/implementation-notes/AA-869.md` (same ECR correction).

## Tradeoffs
- Lost: per-route Count / 4XX / 5XX / Latency in CloudWatch. Nothing reads them: no alarm uses the `AWS/ApiGateway`
  namespace (the CIS 5xx alarm uses ALB metrics, `alert_severity.tf`), there are no dashboards since S263, and the CIS
  ops pages (`api/services/ops_overview/cloudwatch.py`, `ops_status/slo.py`, `ops_status/cw_series.py`) read only
  `ApiName` + `Stage`, which are free and unaffected. Execution logs still carry per-request detail.
- Saved: ~9.6 USD/month (9.26 USD in 29 days of November 2026, 61 % of CloudWatch), and the line no longer grows with
  every new route.

## Should know
- Plan shows an in-place update of `aws_api_gateway_method_settings.stage_defaults` (and `content_throttle[0]` if
  `content_throttle_rate_limit` is set): `metrics_enabled` true → false. No redeploy of the stage, no downtime.
- Stored metrics stop being billed once they receive no data points; the November figure is the baseline to compare
  in the December bill.
