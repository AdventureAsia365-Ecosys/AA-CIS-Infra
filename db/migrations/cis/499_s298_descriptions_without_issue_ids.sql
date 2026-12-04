-- Migration 499: S298 lane l3 (S297 UI evidence F2, AA-1191 lane; memory rule: no issue ids in user-visible text) --
-- the Platform › Settings and Plans text drops every issue id.
--
-- Why. The S297 screenshots of Tenant 360 › Subscription showed the plan feature description of
-- crm.ai_budget_usd_monthly naming a repo job, an issue id and a migration number, and 79 setting descriptions on
-- Platform › Settings carry an issue id ("Platform > Compliance (AA-…)", "(AA-789)", ...). Issue ids belong in code
-- comments, tests and PRs, never in text an administrator or a tenant reads.
--
-- What.
--   1. The block between "settings-edit:begin" and "settings-edit:end" (read by scripts/settings/gen_compiled_defaults.py
--      into shared/settings/compiled_defaults.json, regenerated in this PR; the seed-parity test keeps them equal): the
--      description of the 79 keys whose text names an issue id, with the id removed and the sentence kept readable.
--      Nothing else changes: label, guide, value type, bounds, default, approval, impact and enforcement stay.
--   2. shared.entitlement_feature: the descriptions of crm.ai_budget_usd_monthly (CIS 447) and
--      ai.budget_addon_usd_monthly (CIS 435) in plain words (no repo job, issue id or migration number).
--   3. Post-checks: every edited row holds its new text, and no setting or feature description names an issue id.
--   4. Register 499.
--
-- Behaviour on apply. None for running code: the reader and the admin page serve the compiled defaults (regenerated
-- from this block in the same PR); the table rows follow. No value row changes.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): UPDATEs of existing config rows and DO blocks.
-- No readiness raise. MIG-4 deviation, the CIS 424 / 427 / 460 / 468 precedent: this file ships in ONE PR with the
-- regenerated compiled_defaults.json, because the seed-parity test binds this block, the generator and
-- compiled_defaults.json together (either half alone is red). On Dev, Infra Migration Apply once every job table is
-- idle (root ADR 0017a). DM-6.1: no personal data (definition text). DM-7.1: no new table.
--
-- Number. 498 is the newest CIS migration on main (29/11/2026). If the owner main max + 1 differs at merge, renumber
-- (git grep '499' here, in tests/integration/test_s298_migration_499.py, compiled_defaults.json's _generated line and
-- docs/implementation-notes/AA-1191-s298-no-issue-ids.md).
--
-- Locks. UPDATEs of 79 rows of shared.setting_definition and 2 rows of shared.entitlement_feature, small tables read by
-- no hot path; the definition guard trigger (CIS 407) allows the file's role, cis_owner; the entitlement_feature
-- trigger (CIS 353) fires only on retired_at, value_kind, unit and product. lock_timeout 5s. Re-runnable (the
-- Integration Tests replay every file): each UPDATE skips an equal row.
--
-- Rollback (a new forward migration): the previous descriptions are in the files that seeded them; nothing reads the
-- text but the admin pages.

BEGIN;
SET LOCAL lock_timeout = '5s';

-- settings-edit:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted block)
CREATE TEMP TABLE IF NOT EXISTS m499_edit (key text PRIMARY KEY, doc jsonb NOT NULL) ON COMMIT DROP;
INSERT INTO m499_edit (key, doc)
SELECT e.doc ->> 'key', e.doc
  FROM jsonb_array_elements($edit$[
{"key": "cis.compliance.access_review_max_age_days", "description": "Platform > Compliance: the check last_access_review passes while the newest access review listed in the root security index (docs/security/README.md, Access reviews) is at most this many days old. Older, the check fails and the access controls it feeds drop."},
{"key": "cis.compliance.applicability_review_max_age_days", "description": "Platform > Compliance: a row of the applicability matrix (which law applies to which market and data segment) assessed longer ago than this many days shows a Review due badge on the Obligations tab. Display only: it never changes an obligation state."},
{"key": "cis.compliance.campaign_consent_violations_max", "description": "Platform > Compliance: the check campaign_consent_enforced passes while the partner CRM counts at most this many marketing messages sent in the window (cis.compliance.campaign_consent_window_days) to a contact whose latest marketing consent at send time was not a yes, or who was on the suppression list. Counts only, across agencies."},
{"key": "cis.compliance.campaign_consent_window_days", "description": "Platform > Compliance: how many days back the partner CRM counts marketing sends and consent decisions for the campaign consent and consent capture checks (passed to the CRM's read-only privacy evidence route, which caps it)."},
{"key": "cis.compliance.ci_scan_max_age_days", "description": "Platform > Compliance: the check ci_image_scan_sbom passes while the newest CI run of every image repo that reached main (the merge queue) scanned the image, wrote an SBOM and is at most this many days old; the oldest of those scans decides. Older, the check fails and the vulnerability controls it feeds drop: a scan that stopped running is not fresh evidence."},
{"key": "cis.compliance.collector_heartbeat_hours", "description": "Platform > Compliance: a collector (phase 1: the root daily workflow compliance-evidence.yml) whose newest published run is older than this many hours is shown as silent, and every check it feeds counts as an error instead of keeping its last result. The heartbeat itself is a check that controls can map to."},
{"key": "cis.compliance.consent_capture_max_age_days", "description": "Platform > Compliance: the check consent_capture_present passes while the newest consent decision the partner CRM recorded (any agency, any purpose; counts and dates only) is at most this many days old. Older, consent capture is not shown to be working and the consent obligations read not met."},
{"key": "cis.compliance.docs_overdue_max", "description": "Platform > Compliance: the check docs_review_overdue passes while at most this many root docs pages are past their last_reviewed plus review_every_days (the same rule as the weekly docs freshness report)."},
{"key": "cis.compliance.drill_max_age_days", "description": "Platform > Compliance: the check last_restore_drill passes while the newest passed drill in the root drill index (docs/ops/drills/README.md) is at most this many days old. Older, the check fails and the backup and continuity controls it feeds drop."},
{"key": "cis.compliance.erasure_drill_max_age_days", "description": "Platform > Compliance: the check last_erasure_drill passes while the newest live erasure drill in the root retention and erasure run log (docs/legal/retention-log.md, Runs) is at most this many days old. Older, the data subject request obligations it backs read not met."},
{"key": "cis.compliance.exception_max_days", "description": "Platform > Compliance: the expiry date of a compliance exception (an accepted risk on a control, a check or a vulnerability) may be at most this many days after the day it is proposed; an approval re-checks it. A shorter window forces the risk to be looked at again sooner."},
{"key": "cis.compliance.legal_docs_overdue_max", "description": "Platform > Compliance: each legal document check (records of processing, data processing agreement and annexes, sub-processor list, Vietnam transfer dossier, data subject request runbook, consent capture) passes while at most this many of its pages are past their own review cycle (last_reviewed plus the page's review_every_days, the same rule as the weekly docs freshness report). A page that is missing, superseded or undated is an error, whatever this value."},
{"key": "cis.compliance.partial_weight", "description": "Platform > Compliance: the weighted Evidenced % counts a requirement that is only partly covered (a met control mapped as partial, or a partly met control however it is mapped) as this fraction of a met requirement. The strict % ignores partial coverage. The November 2026 hand assessment used 0.5."},
{"key": "cis.compliance.prowler_critical_high_max", "description": "Platform > Compliance: the check prowler_critical_high passes while the newest weekly Prowler scan has at most this many failing findings of severity critical or high. More, the check fails and the cloud configuration controls it feeds drop. Findings the business accepted belong in an approved exception, not in a higher number here."},
{"key": "cis.compliance.reference_scores", "description": "Platform > Compliance: the one-off assessed score per framework (percent, the hand assessment of 20/11/2026) drawn as a reference line beside the Evidenced %. Display only: it never changes a computed score. Keys are framework ids of the compliance register (iso27001:2022, soc2:2017, iso42001:2023, owasp-top10:2021, owasp-llm:2025); a framework without a key has no reference line."},
{"key": "cis.compliance.retention_live_max_age_days", "description": "Platform > Compliance: the check retention_live_enabled passes while every retention job kind of the CIS job runner finished a LIVE run (one that may delete rows) at most this many days ago; the oldest of those newest live runs decides, and a kind with no live run at all fails it. Scheduled runs fall back to DRY RUN after a retention window changes and stay there until a live run of the new window is approved, and a held run deletes nothing either, so recent runs alone do not prove old data goes. Older, the storage limitation obligations it backs read not met."},
{"key": "cis.compliance.retention_run_max_age_days", "description": "Platform > Compliance: the check retention_runs_recent passes while every retention job kind of the CIS job runner (llm call log, tenant API usage, jobs, decision log, cost snapshots) finished a run at most this many days ago; the oldest of those newest runs decides. Older, the storage limitation obligations it backs read not met: a retention schedule that stopped is not evidence."},
{"key": "cis.compliance.review_max_age_days", "description": "Platform > Compliance: the check monthly_review_recent passes while the newest Security posture monthly review recorded on the page is at most this many days old. Older, the check fails and the management review controls it feeds drop."},
{"key": "cis.compliance.validity_hours.aws_nightly", "description": "Platform > Compliance: how many hours a result of the nightly AWS read-only check (AA-CIS-Infra workflow compliance-aws.yml: CloudTrail, S3 public access block, KMS rotation, IAM MFA, open security groups, RDS and ECR settings, the WAF rate rule, alarms on the alerts topic) counts after it was collected. Older evidence is stale: its check no longer passes and the Evidenced % of every framework it maps to drops."},
{"key": "cis.compliance.validity_hours.cis_db", "description": "Platform > Compliance: how many hours a result the CIS API collects from its own database (source cis_db: the retention runs of the job runner) counts after it was collected. Older evidence is stale and the privacy obligations it backs read not met. The page collects these results when an administrator presses Refresh evidence."},
{"key": "cis.compliance.validity_hours.crm_ops", "description": "Platform > Compliance: how many hours a result the page reads from the partner CRM (source crm_ops: consent capture and campaign sends to opted-in contacts only, counts across agencies) counts after it was collected. Older evidence is stale and the marketing obligations it backs read not met."},
{"key": "cis.compliance.validity_hours.prowler_weekly", "description": "Platform > Compliance: how many hours the result of the weekly Prowler scan of the AWS account (AA-CIS-Infra workflow compliance-aws.yml, free open source scanner, no Security Hub) counts after it was collected. Older, the scan checks are stale and the controls they feed drop."},
{"key": "cis.compliance.validity_hours.root_daily", "description": "Platform > Compliance: how many hours a result of the root daily collector (AA-Ecosys workflow compliance-evidence.yml: branch rules, CodeQL, scheduled guards, the SBOM and Trivy gate, the registers kept in the repo) counts after it was collected. Older evidence is stale: its check no longer passes and the Evidenced % of every framework it maps to drops. Applied whenever the page or the daily snapshot computes a score, to evidence already stored too."},
{"key": "cis.content.t2_rerun_alert_pct", "description": "The share of cis.content.t2_rerun_monthly_cap_usd at which the operators are alerted (bell + e-mail). Seeded now (tech lead S285 A2: alert at 80 %); not enforced yet: the content refresh job reads it once it ships."},
{"key": "cis.content.t2_rerun_monthly_cap_usd", "description": "The billed model cost a calendar month (UTC) may spend on the automatic rewrite of the agencies' tour copies when a tour's facts change (FactSheet diff; wording-only edits never trigger it). At the cap the copies are only marked stale and the agencies notified. Seeded now (tech lead S285 A2: 10 USD a month on Dev, alert at 80 %, cis.content.t2_rerun_alert_pct); not enforced yet: the content refresh job reads it once it ships."},
{"key": "cis.ops.status_client_error_warn_pct", "description": "On the Ecosystem status page (/admin/overview, api/services/ops_status/) an app whose share of requests answered with a 4xx (API Gateway 4XXError over Count) is at or above this over the time range shows its 4xx share on its tile in amber and is listed under Needs attention (SEV3). Below it the 4xx share stays off the tile. Advisory S285 default 10 %."},
{"key": "cis.ops.status_error_rate_crit_pct", "description": "On the Ecosystem status page (/admin/overview, api/services/ops_status/) an app whose server error share over the time range is at or above this turns red and is listed under Needs attention as SEV2; the 5xx chart draws it as the solid critical line with the shaded band above. Kept above the warn value by the page (the higher of the two wins). Advisory S285 default 5 %."},
{"key": "cis.ops.status_error_rate_warn_pct", "description": "On the Ecosystem status page (/admin/overview, api/services/ops_status/) an app whose share of requests answered with a server error (API Gateway 5XXError over Count, Lambda Errors over Invocations) is at or above this over the chosen time range turns amber, is listed under Needs attention (SEV3) and the 5xx chart draws this as its dashed warn line. Advisory S285 default 1 %."},
{"key": "cis.ops.status_guard_stale_hours", "description": "On the Ecosystem status page (/admin/overview, api/services/ops_status/) a nightly guard or probe (schema dump, isolation probe, tour liveness gate, freshness probe, delivery metrics) whose last result is older than this is listed under Needs attention as \"did not run\" (SEV3). Mockup v2 default 30 hours (one night plus a late cron)."},
{"key": "cis.ops.status_history_days", "description": "On the Ecosystem status page (/admin/overview, api/services/ops_status/) a custom time range may start at most this many days back (and the 7 d preset needs at least 7). It should not exceed the proposed retention of the ops samples (14 days, root data standards DM-7.1); a longer range shows empty history, never green. Mockup v2 default 14."},
{"key": "cis.ops.status_lambda_p95_limit_ms", "description": "On the Ecosystem status page (/admin/overview, api/services/ops_status/) the TripPlanner Lambdas (browse, assembly; AI answers take seconds by design) are judged against this p95 duration instead of the API latency values: at or above it the app turns amber (SEV3). The latency chart draws it as the TripPlanner limit line. Mockup v2 default 6000 ms."},
{"key": "cis.ops.status_min_requests", "description": "On the Ecosystem status page (/admin/overview, api/services/ops_status/) an error share (5xx, 4xx) is judged against its warn and critical values only when the app served at least this many requests in the time range (or in one chart step); below it the share is shown grey as \"few requests\", so two failed calls on a quiet night do not page anyone. Advisory S285 default 50."},
{"key": "cis.ops.status_p95_crit_ms", "description": "On the Ecosystem status page (/admin/overview, api/services/ops_status/) an API whose p95 over the time range is at or above this turns red (SEV2) and the latency chart draws it as the solid critical line. The page keeps it above the warn value. Advisory S285 default 3000 ms."},
{"key": "cis.ops.status_p95_warn_ms", "description": "On the Ecosystem status page (/admin/overview, api/services/ops_status/) an API (CIS and Booking API Gateway Latency) whose p95 over the time range is at or above this turns amber (SEV3) and the latency chart draws it as the dashed warn line. Advisory S285 default 1500 ms."},
{"key": "cis.ops.status_queue_wait_crit_min", "description": "On the Ecosystem status page (/admin/overview, api/services/ops_status/) a job queue whose oldest due job has waited at least this many minutes turns red (SEV2) and the queue chart draws it as the solid critical line. The page keeps it above the warn value. Advisory S285 default 60 minutes."},
{"key": "cis.ops.status_queue_wait_warn_min", "description": "On the Ecosystem status page (/admin/overview, api/services/ops_status/) a job queue (shared.job, crm.job) whose oldest due job has waited at least this many minutes for a worker turns amber (SEV3); the queue chart draws it as the dashed warn line. The in-app check jobs_starved keeps its own value (cis.ops.jobs_starved_after_s). Advisory S285 default 15 minutes."},
{"key": "cis.ops.status_rds_connections_crit_pct", "description": "On the Ecosystem status page (/admin/overview, api/services/ops_status/) the database connections tile turns red (SEV2) at or above this share of max_connections. The page keeps it above the warn value. Default 95 %."},
{"key": "cis.ops.status_rds_connections_warn_pct", "description": "On the Ecosystem status page (/admin/overview, api/services/ops_status/) the database connections tile (RDS DatabaseConnections over the server's max_connections) turns amber (SEV3) at or above this share. Per-role limits are the in-app check rds_role_connections (cis.ops.role_connections_pct). Default 80 %."},
{"key": "cis.ops.status_rds_cpu_crit_pct", "description": "On the Ecosystem status page (/admin/overview, api/services/ops_status/) the shared database tile turns red (SEV2) when the RDS CPU average of a chart step is at or above this. The page keeps it above the warn value. Default 90 %."},
{"key": "cis.ops.status_rds_cpu_warn_pct", "description": "On the Ecosystem status page (/admin/overview, api/services/ops_status/) the shared database tile turns amber (SEV3) when the RDS CPUUtilization average of a chart step is at or above this; the tile chart draws it as the dashed warn line. A CloudWatch alarm on the same metric stays the authority at its own limit. Advisory S285 default 70 %."},
{"key": "cis.ops.status_role_connections_crit_pct", "description": "On the Ecosystem status page (/admin/overview, api/services/ops_status/) the busiest login role tile turns red (SEV2) at or above this share of the role's CONNECTION LIMIT; it turns amber at the in-app check value cis.ops.role_connections_pct. Read from the ops samples the sampler writes every 5 minutes. Default 95 %."},
{"key": "cis.ops.status_stale_factor", "description": "On the Ecosystem status page (/admin/overview, api/services/ops_status/) a section whose source answered longer ago than this many times its refresh time turns grey and reads \"stale\" (Sources and freshness), so an old value is never read as green. Mockup v2 default 3."},
{"key": "cis.ops.status_uptime_slo_pct", "description": "On the Ecosystem status page (/admin/overview, api/services/ops_status/) each runtime's uptime (share of 5-minute samples in which it was healthy over the time range; a degraded sample counts as down) is compared with this objective, and the error budget left is shown. Dev numbers. Mockup v2 default 99.5 %."},
{"key": "cis.ops.status_xid_age_crit", "description": "On the Ecosystem status page (/admin/overview, api/services/ops_status/) the transaction ID age tile turns red (SEV2) at or above this; it turns amber at the in-app check value cis.ops.xid_age_limit. PostgreSQL stops accepting writes near 2,000,000,000. Default 1,500,000,000."},
{"key": "cis.quality.a1_missing_field_cap", "description": "A MISSING_FIELD finding caps the A1 validate score at this value, below the pass line. Must stay under the pass line. Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality.auto_upgrade_threshold", "description": "An opted-in A1 rewrite on the cheap model that scores under this is re-run once on the stronger model. Was the env var AUTO_UPGRADE_THRESHOLD (not set anywhere: 8.5). Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality.brand_fit_repeat_band_high", "description": "High end (inclusive) of the brand-fit re-score band. Must not be under the low end. Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality.brand_fit_repeat_band_low", "description": "Low end (inclusive) of the band where an unseeded brand-fit judge score is re-scored twice and the median kept. Must not exceed the high end. Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality.judge_tie_band", "description": "Half-width of the band around the judge pass line where the Jev a1_brand_fit question breaks a tie. Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality.t2_cross_brand_overlap_warn", "description": "Word 5-gram Jaccard of two brands' versions of one tour at or above which the deterministic cross-brand check warns (an earlier measurement found a mean of 0.18, max 0.37). Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality_modes.t10_f14_floor", "description": "repair: a social piece under its length floor gets the attempt-1 rewrite. warn: the kill switch, reported only. Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality_modes.t10_f9_brand_style", "description": "warn: off-brand wording is reported only. repair: on attempt 1 a flagged body sentence gets one sentence repair (never a hold). Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality_modes.t10_seed_align", "description": "off: the checks do not run. shadow: recorded only. repair: a finding gets one sentence repair, never a hold. hold: like repair, and a promoted fact class may hold (until a class is promoted, hold reads as repair). Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality_modes.t10_seed_align_brief_recipe_leak", "description": "Mode of the seed-align class brief_recipe_leak; inherit = the mode of every class above. Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality_modes.t10_seed_align_difficulty_promise", "description": "Mode of the seed-align class difficulty_promise; inherit = the mode of every class above. Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality_modes.t10_seed_align_naming_note_leak", "description": "Mode of the seed-align class naming_note_leak; inherit = the mode of every class above. Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality_modes.t10_seed_align_near_as_at", "description": "Mode of the seed-align class near_as_at; inherit = the mode of every class above. Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality_modes.t10_seed_align_optional_as_planned", "description": "Mode of the seed-align class optional_as_planned; inherit = the mode of every class above. Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality_modes.t10_seed_align_orphan_opener", "description": "Mode of the seed-align class orphan_opener; inherit = the mode of every class above. Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality_modes.t10_seed_align_paraphrased_repeat", "description": "Mode of the seed-align class paraphrased_repeat; inherit = the mode of every class above. Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality_modes.t10_seed_align_planned_as_optional", "description": "Mode of the seed-align class planned_as_optional; inherit = the mode of every class above. Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality_modes.t10_seed_align_scopeless_superlative", "description": "Mode of the seed-align class scopeless_superlative; inherit = the mode of every class above. Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality_modes.t10_seed_align_world_share_unsupported", "description": "Mode of the seed-align class world_share_unsupported; inherit = the mode of every class above. Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality_modes.t2_judge_gate", "description": "The score a T2 tenant rewrite is gated on: brand_fit (brand fit alone, mission logged as a diagnostic), brand_fit_mission (brand fit capped when the mission is absent) or combined (the earlier rule). Seeded from the worker's Terraform value (brand_fit; the code default was brand_fit_mission). The worker env var is no longer read (removed from Terraform in lane L6). Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality_modes.t3_background_facts", "description": "On: T3 grounding accepts past years, centuries and elevations of named places as background, never trip activities, services or times the source lacks. Seeded from the worker's Terraform value (on; the code default was off). The worker env var is no longer read (removed from Terraform in lane L6). Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality_modes.t7_debate", "description": "rank: flagged Slate candidates are ordered after unflagged ones, none dropped. cut: flagged candidates are cut, worst first, up to the cut fraction below. Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.quality_modes.t9_brief_grounding", "description": "off: the angle brief goes to the writer as written. r9: clauses of the brief the seed does not support are dropped before the writer sees it. Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.reports.partner_activation_days", "description": "Reports EX-03 and EX-07: a Content studio tenant counts as activated (K-PART-ACT) when its first piece is published within this many days of the tenant's creation. Read by services/reports/partners.py when the report is generated; no other code reads it."},
{"key": "cis.reports.partner_low_use_months", "description": "Report EX-03 (K-PART-QUOTA): how many consecutive months, ending with the report's month, a partner's quota use must stay below cis.reports.partner_low_use_quota_pct before it is listed as a churn risk. Read by services/reports/partners.py when the report is generated."},
{"key": "cis.reports.partner_low_use_quota_pct", "description": "Report EX-03 (K-PART-QUOTA): a partner with a live subscription whose quota use stays below this percent of its own plan quota for the number of months in cis.reports.partner_low_use_months is listed as a churn risk. Read by services/reports/partners.py when the report is generated."},
{"key": "cis.reports.partner_stuck_days", "description": "Report EX-07: a partner that is not activated yet and has spent more than this many days on one onboarding step (Content studio: created, first member, brand brief, first approved piece; CRM: agency created without an active owner) is listed as stuck (K-ONB-STUCK). Read by services/reports/partners.py when the report is generated."},
{"key": "cis.reports.partner_upsell_quota_pct", "description": "Report EX-03 (K-PART-QUOTA): a partner whose monthly quota use (Content studio tours or API calls, CRM seats) is at or above this percent of its own plan quota is listed as an upsell candidate. Read by services/reports/partners.py when the report is generated."},
{"key": "cis.seo.dfs_queue_recover_days", "description": "Research cache: a DataForSEO Standard queue task that was paid for at post but never collected (a worker restart or a job retry during the wait) is collected free by the next run that needs the same keywords, when it was posted within this many days, instead of being posted and paid again. 0 = never collect an older task. DataForSEO keeps a task's result for 30 days. Read by services/seo_intelligence/dfs_queue.py before every queued post."},
{"key": "cis.seo.research_serp_fresh_days", "description": "Research cache: a keyword's search results page (People Also Ask questions, related searches, organic domains), bought from DataForSEO, is reused without a new purchase for this many days (acp_contract.search_demand.paa_retrieved_on), and a place's SERP research (segment_research_log tier serp) counts as fresh for as long. Read by services/seo_intelligence/research_cache.py before every SERP purchase, by the stale plan and by the preview estimate of segment research."},
{"key": "cis.seo.research_volume_fresh_days", "description": "Research cache: a keyword's search volume in a market, bought from DataForSEO, is reused without a new purchase for this many days (acp_contract.search_demand.retrieved_on), and a place's volume research (segment_research_log tier volume) counts as fresh for as long. Read by services/seo_intelligence/research_cache.py before every volume purchase, by the stale plan and by the preview estimate of segment research."},
{"key": "cis.spend.dfs_call_estimate_usd", "description": "Worst-case price of one DataForSEO call per endpoint label, used for the pre-call budget check before the real price is known. Keep it at or above the price DataForSEO charges (the queue prices were once 2.4x off). Every price is above 0; a label left out keeps its seeded price."},
{"key": "cis.spend.environment", "description": "Which AI spend rules CIS follows (tech lead policy S283). dev = hard caps everywhere: a tenant AI budget that cannot be read stops the tenant's Content studio writing until it can. prod = pay per use: only a tenant's plan allowance stops its AI; a budget that cannot be read degrades with a warning (log + admin bell) and the call goes on. Read by shared/llm_client/tenant_budget.py."},
{"key": "cis.t7.debate_contested_cut", "description": "A Slate candidate whose keyword contested score is at or above this is flagged contested (the Laos sample never passed 0.33). Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."},
{"key": "cis.t7.debate_max_cut_fraction", "description": "In debate mode cut, at most this share of one Channel's candidate list is cut in one Slate run. Evidence required: an eval or golden-set run id, or a $0 replay of stored pieces that shows the new verdicts."}
]$edit$::jsonb) AS e (doc)
ON CONFLICT (key) DO UPDATE SET doc = EXCLUDED.doc;
-- settings-edit:end

UPDATE shared.setting_definition AS d
   SET description = e.doc ->> 'description'
  FROM m499_edit AS e
 WHERE d.key = e.key
   AND d.description IS DISTINCT FROM e.doc ->> 'description';

UPDATE shared.entitlement_feature AS f
   SET description = v.description
  FROM (VALUES
    ('crm.ai_budget_usd_monthly',
     'USD a month of CRM AI drafting this plan gives the agency: its monthly AI budget and the highest budget its '
     'owner may set. No limit = the CRM platform settings decide.'),
    ('ai.budget_addon_usd_monthly',
     'USD a month this plan adds to the tenant''s AI budget (crm / tripplanner plans); never on a content plan. It '
     'is added to the AI budget of the tenant''s content plan (ai.budget_usd_monthly).')
  ) AS v (feature_key, description)
 WHERE f.feature_key = v.feature_key
   AND f.description IS DISTINCT FROM v.description;

-- Post-checks: every edited setting holds its new text; no setting or feature description names an issue id.
DO $check$
DECLARE
    missing text;
    with_id text;
BEGIN
    SELECT string_agg(e.key, ', ' ORDER BY e.key) INTO missing
      FROM m499_edit AS e
     WHERE NOT EXISTS (SELECT 1 FROM shared.setting_definition AS d
                        WHERE d.key = e.key AND d.description = e.doc ->> 'description');
    IF missing IS NOT NULL THEN
        RAISE EXCEPTION 'CIS 499: no definition or not edited: %', missing;
    END IF;
    SELECT string_agg(k, ', ' ORDER BY k) INTO with_id
      FROM (SELECT key AS k FROM shared.setting_definition WHERE description ~ '(^|[^A-Za-z0-9])AA-[0-9]+'
            UNION ALL
            SELECT feature_key FROM shared.entitlement_feature WHERE description ~ '(^|[^A-Za-z0-9])AA-[0-9]+') AS t;
    IF with_id IS NOT NULL THEN
        RAISE EXCEPTION 'CIS 499: a description still names an issue id: %', with_id;
    END IF;
END
$check$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('499', now(), 'S298: no issue id in the Platform Settings and Plans description text')
ON CONFLICT (version) DO NOTHING;

COMMIT;
