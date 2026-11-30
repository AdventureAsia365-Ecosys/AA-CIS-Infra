-- Migration 507: AA-838 / AA-1197 (S299) — the window settings of two new retention kinds (the status page's event
-- timeline and the external check results) with their delete grants, and the coverage tolerance of the monthly cost
-- statement as two settings.
--
-- Why.
--   AA-838 (C4.3 weekly DB review W49, follow-up of CIS 504). acp_shared.ops_event (CIS 475, the status page's event
--   timeline: deploys, failed rollouts, alarm periods, service drops) and acp_shared.ops_external_check (CIS 485 / 492,
--   one row per public target per external check run, about 800 rows a day) were created with a proposed DM-7.1
--   window (30 days and 14 days) but no deletion job. The code PR of this change adds the retention kinds
--   retention_ops_event and retention_ops_external_check (the AA-825 runner, no archive, no rollup, DRY RUN first);
--   their windows are policy values (tech lead S279: never a code literal), so each is one administrator-edited key
--   read through services/retention/policy.py WINDOW_SETTINGS like the other retention windows.
--   AA-1197 (S299 live check of the cost statement). cost_statement.covered_by_bill decides whether an account's stored
--   AWS bill covers the Bedrock spend the ledger says it served (not when the ledger exceeds the bill by more than
--   max(1 USD, 20 % of the bill)). The fix shipped the tolerance as two code constants because it had no migration;
--   this file makes them settings, the constants stay only as the reader's fallback.
--
-- What:
--   1. Four rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in the same change), app cis, scope platform, impact low, no evidence,
--      no env override, enforced (services/retention/policy.py and api/services/cost_statement_settings.py name them):
--        cis.retention.ops_event_days                  int days 14-365, default 30, maker-checker (area retention)
--        cis.retention.ops_external_check_days         int days 7-90, default 14, maker-checker (area retention)
--        cis.spend.statement_cover_tolerance_usd       usd 0-100, default 1, single approval (area spend)
--        cis.spend.statement_cover_tolerance_share     numeric 0-1, default 0.2, single approval (area spend)
--      Their plain labels and EN + VI operator guides ship on the seed rows (CIS 416 rule). The jobs never delete what a
--      page still shows: both windows are floored by cis.ops.status_history_days (the longest custom range of the
--      status page; WINDOW_FLOORS), an event is deleted only once it has ended (its ended_at is older than the
--      window; an open alarm or deploy is never a candidate), and an event inside the timeline of any incident (from
--      the largest incident lookback before it was declared until it was resolved, or now) is kept with the incident,
--      which is kept for good.
--   2. Index ops_event_ended_at_idx: btree (ended_at, event_id) WHERE ended_at IS NOT NULL, the keyset of the event
--      retention kind (its retention column is ended_at). The table holds a few hundred rows; the build is instant.
--   3. GRANT DELETE ON acp_shared.ops_event, acp_shared.ops_external_check TO cis_app (the worker's runtime role runs
--      the retention jobs). CIS 475 granted ops_event SELECT, INSERT, UPDATE and CIS 485 granted ops_external_check
--      SELECT, INSERT only ("no deletion job yet"); on Dev the acp_shared default privileges of cis_owner already give
--      cis_app DELETE on both (db-schema-reference.md), so this is a no-op there and makes the grant explicit (and the
--      replayed test database match Dev), the CIS 504 precedent for ops_sample.
--   4. The table comments of both tables name their retention kind (they said "no deletion job yet").
--   5. Register 507.
--
-- Behaviour on apply. None for running code: no value row is seeded, the job and the statement read the compiled
-- defaults until an administrator approves another value; the first scheduled run of each new kind is a DRY RUN and
-- stays one until a manual live run with the approved count (DM-7.2). The statement's tolerance defaults equal the
-- constants it used (1 USD, 0.2). No data changes. DM-6.1: no personal data. DM-7.1: no new table (the rows of both
-- tables exist; the root PR of this change updates them).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table, a
-- GRANT and a plain CREATE INDEX on a small table (CIS 504 precedent). One PR with the readers (a seed with no reader
-- fails the settings lint, S299 CIS 505 lesson); the readers serve the compiled defaults while the rows are missing and
-- the runner works without the index, so readiness does not require 507. Applied on Dev by Infra Migration Apply once
-- every job table is idle (root ADR 0017a). lock_timeout 5s bounds the waits.
--
-- Number. CIS main max is 506 on 30/11/2026 and another S299 lane may take 508, so 507. If the owner main max + 1
-- differs at merge, renumber: git grep '507' in this file, compiled_defaults.json's _generated line,
-- tests/integration/test_s299_ops_retention_cover.py, docs/implementation-notes/S299-jev-spend-ops-sample.md and
-- docs/implementation-notes/AA-1197.md.
--
-- Locks. The index build and the GRANT / COMMENT take a short lock on acp_shared.ops_event (the 5-minute sampler's
-- INSERT waits at most lock_timeout) and GRANT / COMMENT one on acp_shared.ops_external_check; one INSERT ... ON
-- CONFLICT on shared.setting_definition (the definition guard trigger allows the file's role, cis_owner).
-- Re-runnable: IF NOT EXISTS and ON CONFLICT DO NOTHING; GRANT and COMMENT are idempotent.
--
-- Rollback (a new forward migration, after the code is reverted): DELETE the keys' value rows first, then the keys;
-- DROP INDEX acp_shared.ops_event_ended_at_idx. Keep the DELETE grants unless the retention kinds are removed too (Dev
-- had them before 507 through the default privileges).

BEGIN;
SET LOCAL lock_timeout = '5s';

CREATE INDEX IF NOT EXISTS ops_event_ended_at_idx
    ON acp_shared.ops_event (ended_at, event_id)
    WHERE ended_at IS NOT NULL;

COMMENT ON INDEX acp_shared.ops_event_ended_at_idx IS
    'AA-838 (507): the keyset of the retention kind retention_ops_event (ended events only)';

GRANT DELETE ON acp_shared.ops_event TO cis_app;
GRANT DELETE ON acp_shared.ops_external_check TO cis_app;

COMMENT ON TABLE acp_shared.ops_event IS
    'AA-1140 (CIS 475): the event timeline of the Ecosystem status page: ECS deployments (deploy markers), failed '
    'rollouts, CloudWatch alarm periods (alarm bands), services below their desired count. Written by the status '
    'sampler (job kind ops_status_sample), idempotent by dedupe_key. Retention (CIS 507, DM-7.1): the job kind '
    'retention_ops_event deletes an event whose ended_at is older than cis.retention.ops_event_days (default 30), never '
    'an open event, never inside the longest custom range of the status page or the timeline of an incident; DRY RUN '
    'first.';

COMMENT ON TABLE acp_shared.ops_external_check IS
    'AA-1142 (CIS 485): one result of the external synthetic checks (the CIS worker job ops_external_check and the root '
    'repo workflow External checks) for one public target: DNS, TLS and its certificate end date, the health path. '
    'Retention (CIS 507, DM-7.1): the job kind retention_ops_external_check deletes rows older than '
    'cis.retention.ops_external_check_days (default 14), never inside the longest custom range of the status page; DRY '
    'RUN first.';

-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.retention.ops_event_days", "app": "cis", "area": "retention", "label": "Status events: days kept after they end", "description": "Days an event of the Ecosystem status page's timeline in acp_shared.ops_event (a deploy, a failed rollout, an alarm period, a service below its desired count) is kept after it ended before the retention job retention_ops_event deletes it. No archive and no rollup. An event that has not ended is never deleted, nor one inside the timeline of an incident (incidents are kept for good). The window in force is never below the longest custom range of the status page (cis.ops.status_history_days). Changing it makes the next scheduled run a DRY RUN again.", "value_type": "int", "unit": "days", "min_value": 14, "max_value": 365, "allowed_values": null, "default_value": 30, "scope_kind": "platform", "impact": "low", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Days each ended event of the status page's timeline (deploys, failed rollouts, alarm periods, service drops) is stored before it is deleted for good.", "raise": "Older deploys and alarms stay available to look back at; the table keeps a few hundred more rows.", "lower": "Less event history is stored. It never goes below the longest custom range of the status page, and events of an incident's timeline are always kept.", "when": "Keep the default of 30 days. Raise it before a dated review that needs older deploys or alarms.", "example": "With the default of 30 days, an alarm that ended on 1 March is deleted by the first live run after 31 March; an alarm still firing is kept."}, "vi": {"what": "Số ngày mỗi sự kiện đã kết thúc trên dòng thời gian của trang trạng thái (deploy, rollout lỗi, khoảng cảnh báo, dịch vụ thiếu task) được lưu trước khi bị xoá hẳn.", "raise": "Giữ được deploy và cảnh báo cũ hơn để xem lại; bảng giữ thêm vài trăm dòng.", "lower": "Lưu ít lịch sử sự kiện hơn. Không bao giờ thấp hơn khoảng tuỳ chọn dài nhất của trang trạng thái, và sự kiện trong dòng thời gian của một sự cố luôn được giữ.", "when": "Giữ mặc định 30 ngày. Chỉ nâng trước một đợt xem lại có hạn cần deploy hoặc cảnh báo cũ hơn.", "example": "Với mặc định 30 ngày, cảnh báo kết thúc ngày 1/3 bị xoá ở lần chạy thật đầu tiên sau ngày 31/3; cảnh báo còn đang bật thì được giữ."}}},
{"key": "cis.retention.ops_external_check_days", "app": "cis", "area": "retention", "label": "External check results: days kept", "description": "Days a result of the external checks in acp_shared.ops_external_check (DNS, TLS, certificate end date and health path of each public host, from the CIS worker and the GitHub workflow) is kept before the retention job retention_ops_external_check deletes it. No archive and no rollup. The window in force is never below the longest custom range of the status page (cis.ops.status_history_days), so the external strip of any range the page offers stays complete. Changing it makes the next scheduled run a DRY RUN again.", "value_type": "int", "unit": "days", "min_value": 7, "max_value": 90, "allowed_values": null, "default_value": 14, "scope_kind": "platform", "impact": "low", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Days each external check result of the status page (DNS, TLS, certificate and health path of the public hosts) is stored before it is deleted for good.", "raise": "Older external check history stays available; the table keeps about 800 more rows for each extra day.", "lower": "Less history is stored. It never goes below the longest custom range of the status page: that range is kept anyway.", "when": "Keep the default of 14 days, the status page's longest range. Raise it together with a longer range, or for a dated review of an outage.", "example": "With the default of 14 days, a result checked on 1 March is deleted by the first live run after 15 March."}, "vi": {"what": "Số ngày mỗi kết quả kiểm tra từ bên ngoài của trang trạng thái (DNS, TLS, chứng chỉ và đường dẫn health của các host công khai) được lưu trước khi bị xoá hẳn.", "raise": "Giữ được lịch sử kiểm tra bên ngoài cũ hơn; bảng giữ thêm khoảng 800 dòng cho mỗi ngày thêm.", "lower": "Lưu ít lịch sử hơn. Không bao giờ thấp hơn khoảng tuỳ chọn dài nhất của trang trạng thái: khoảng đó vẫn được giữ.", "when": "Giữ mặc định 14 ngày, bằng khoảng dài nhất của trang trạng thái. Chỉ nâng cùng lúc với khoảng dài hơn, hoặc cho một đợt xem lại sự cố có hạn.", "example": "Với mặc định 14 ngày, kết quả kiểm tra ngày 1/3 bị xoá ở lần chạy thật đầu tiên sau ngày 15/3."}}},
{"key": "cis.spend.statement_cover_tolerance_usd", "app": "cis", "area": "spend", "label": "Cost statement: bill coverage tolerance (USD)", "description": "On the monthly cost statement (AI & spend > Spend > Statement), the Amazon Bedrock spend the system ledger says an account served counts as inside that account's stored AWS bill unless it exceeds the bill by more than the larger of this amount and the share cis.spend.statement_cover_tolerance_share of the bill. Beyond it the bill does not cover those calls (a payer change, or Marketplace billed by another payer) and the uncovered part is added as a System ledger (estimate) row. 0-100 USD.", "value_type": "usd", "unit": "USD", "min_value": 0, "max_value": 100, "allowed_values": null, "default_value": 1, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The smallest gap, in USD, between an account's ledger Bedrock spend and its AWS bill that makes the statement count the gap as not covered by the bill.", "raise": "Small gaps are treated as rounding or timing: fewer extra ledger rows, but a real uncovered amount below it is missed.", "lower": "Even small gaps add an uncovered ledger row; at 0 a few cents of price difference already add one.", "when": "Keep the default of 1 USD. Raise it only if months with a few dollars of price or timing difference keep showing uncovered rows.", "example": "With the default 1 USD and 0.2, a bill of 3 USD covers ledger spend up to 4 USD; at 4.50 USD the uncovered 1.50 USD is counted."}, "vi": {"what": "Khoảng chênh nhỏ nhất (USD) giữa chi phí Bedrock trong sổ ghi của hệ thống và hoá đơn AWS của tài khoản khiến bảng kê coi phần chênh là không nằm trong hoá đơn.", "raise": "Chênh nhỏ được coi là làm tròn hoặc lệch thời điểm: ít dòng sổ ghi thêm hơn, nhưng một khoản thật sự không có trong hoá đơn mà nhỏ hơn mức này sẽ bị bỏ sót.", "lower": "Chênh rất nhỏ cũng thêm một dòng không nằm trong hoá đơn; bằng 0 thì vài cent chênh giá đã thêm một dòng.", "when": "Giữ mặc định 1 USD. Chỉ nâng nếu các tháng chỉ lệch vài đô vì giá hoặc thời điểm cứ hiện dòng không nằm trong hoá đơn.", "example": "Với mặc định 1 USD và 0,2, hoá đơn 3 USD bao được chi phí sổ ghi tới 4 USD; ở 4,50 USD thì phần 1,50 USD không nằm trong hoá đơn được cộng."}}},
{"key": "cis.spend.statement_cover_tolerance_share", "app": "cis", "area": "spend", "label": "Cost statement: bill coverage tolerance (share of the bill)", "description": "On the monthly cost statement (AI & spend > Spend > Statement), the share of an account's stored AWS bill by which the ledger's Bedrock spend for that account may exceed the bill and still count as inside it; the tolerance is the larger of this share of the bill and cis.spend.statement_cover_tolerance_usd. Gateway prices and the AWS bill differ by a few percent, so the share keeps those months from adding uncovered rows. 0-1 (0.2 = 20 %).", "value_type": "numeric", "unit": "share", "min_value": 0, "max_value": 1, "allowed_values": null, "default_value": 0.2, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How far, as a share of the AWS bill, an account's ledger Bedrock spend may exceed its bill before the statement counts the excess as not covered.", "raise": "Larger price differences are accepted as inside the bill: fewer uncovered rows, but part of a real payer change can be missed.", "lower": "Smaller differences already add an uncovered ledger row; at 0 only the USD tolerance applies.", "when": "Keep the default of 0.2 (20 %). Lower it if a payer change hides spend that stays within the share.", "example": "With the default 0.2 and 1 USD, a bill of 100 USD covers ledger spend up to 120 USD; at 130 USD the uncovered 30 USD is counted."}, "vi": {"what": "Chi phí Bedrock trong sổ ghi của một tài khoản được vượt hoá đơn AWS bao nhiêu (tính theo tỉ lệ của hoá đơn) trước khi bảng kê coi phần vượt là không nằm trong hoá đơn.", "raise": "Chênh giá lớn hơn vẫn được coi là nằm trong hoá đơn: ít dòng không nằm trong hoá đơn hơn, nhưng có thể bỏ sót một phần khi đổi bên trả tiền thật.", "lower": "Chênh nhỏ hơn đã thêm một dòng sổ ghi không nằm trong hoá đơn; bằng 0 thì chỉ còn mức USD.", "when": "Giữ mặc định 0,2 (20 %). Hạ xuống nếu một lần đổi bên trả tiền làm ẩn chi phí vẫn nằm trong tỉ lệ này.", "example": "Với mặc định 0,2 và 1 USD, hoá đơn 100 USD bao được chi phí sổ ghi tới 120 USD; ở 130 USD thì phần 30 USD không nằm trong hoá đơn được cộng."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('507', now(), 'AA-838 / AA-1197: ops_event and ops_external_check retention windows and delete grants; '
                      'cost statement bill coverage tolerance settings')
ON CONFLICT (version) DO NOTHING;

COMMIT;
