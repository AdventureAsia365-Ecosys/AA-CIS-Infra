-- Migration 504: AA-838 (S299, C4.3 weekly DB review W49 findings 3 and 7) — a partial index for the Jev credit spend
-- sum, and the window setting of the new retention kind retention_ops_sample.
--
-- Why.
--   Finding 3. shared/jev_credit.py JEV_SPEND_SQL (the Jev credit check of the api sampler every 30 minutes and the
--   Settings card) sums cost_usd of the shared.llm_call_log rows with provider 'typesafe' since the first top-up. No
--   index leads with provider, so every call read the whole created_at window of the ledger (~502k rows, 306 MB): 300
--   calls, mean 302 ms, p95 ~590 ms, about 1,800 blocks from disk per call, 541,111 of cis_app's 1,062,105 disk reads.
--   The code PR of this change reads the closed days that the retention job rolled up from shared.llm_call_daily and
--   only the other days from the raw ledger (the platform_cost.AI_SPEND_SQL split), but the daily rollup is written
--   only by a LIVE retention_llm_call_log run (still DRY RUN, 180-day window), so today every day of the Jev window
--   is a raw day. The raw part needs an index; with this one it is an index-only range scan of the Jev rows.
--   Finding 7. acp_shared.ops_sample (CIS 475, the AA-1140 five-minute status sampler) grows every 5 minutes with no
--   delete: 22,094 rows, 12.8 MB on 30/11. The code PR adds the retention kind retention_ops_sample (no archive, no
--   rollup, DRY RUN first like every retention kind); its window is a policy value (tech lead S279: never a code
--   literal), so it is one administrator-edited key read through WINDOW_SETTINGS like the other retention windows.
--
-- What:
--   1. Index llm_call_log_typesafe_created_idx: btree (created_at) INCLUDE (cost_usd) WHERE provider = 'typesafe'.
--      Partial (Jev rows only), so it stays small; INCLUDE (cost_usd) makes the spend sum an index-only scan. The
--      other provider = 'typesafe' range reads (admin decisions spend by day, the Jev day spend of the cost guard) can
--      use it too. No statement names the index.
--   2. One row in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in the same change), app cis, area retention, scope platform, impact
--      low, maker-checker, no evidence, no env override, enforced (services/retention/policy.py names the key):
--        cis.retention.ops_sample_days   int days, 14-90, default 30
--      Its plain label and EN + VI operator guide ship on the seed row (CIS 416 rule). The job never deletes inside
--      the status page's own windows: the window in force is the largest of this key, cis.ops.status_slo_window_days
--      (the partner CRM's error budget counts its app_health samples, default 30) and cis.ops.status_history_days (the
--      longest custom range, default 14). 14 days (the DM-7.1 proposal) would cut the CRM's 30-day budget window.
--   3. GRANT DELETE ON acp_shared.ops_sample TO cis_app (the worker's runtime role runs the retention job). CIS 475
--      granted SELECT, INSERT, UPDATE only ("no DELETE for the runtime role" until a deletion job exists); on Dev the
--      acp_shared default privileges of cis_owner already gave cis_app DELETE (db-schema-reference.md), so this is a
--      no-op there and makes the grant explicit (and the replayed test database match Dev). The table comment now names
--      the retention kind. acp_shared.ops_event keeps no DELETE grant from migrations (no deletion job yet).
--   4. The description of cis.ops.status_history_days (CIS 475 / 499) said the ops samples' "proposed retention" is 14
--      days; it now names the retention kind and says the samples are kept at least this long (settings-edit block).
--   5. Register 504.
--
-- Behaviour on apply. None for running code: no value row is seeded, and the job reads the compiled default (30) until
-- an administrator approves another value; the first scheduled run of the new kind is a DRY RUN and stays one until a
-- manual live run with the approved count (DM-7.2). The code works without the index (slower), so readiness does not
-- require 504. No data changes. DM-6.1: no personal data. DM-7.1: no new table (the ops_sample row exists; the root PR
-- of this change updates it).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a plain CREATE INDEX on shared.llm_call_log
-- (~502k rows, above the expand runner's 100k-row MIG-10 threshold) and config rows in existing tables, the CIS 319
-- precedent for indexes on this ledger. CREATE INDEX CONCURRENTLY cannot run inside the DB Migrate transaction; the
-- plain build holds a SHARE lock on llm_call_log (readers go on, ledger INSERTs wait) for the seconds the build takes
-- (it scans the table once; the index itself holds only the Jev rows). Applied on Dev by Infra Migration Apply once
-- every job table is idle (root ADR 0017a). lock_timeout 5s bounds the wait for the lock.
--
-- Number. CIS main max is 502 on 30/11/2026 and S299 lane L6 holds 503 on its branch, so 504. If the owner main max + 1
-- differs at merge, renumber: git grep '504' in this file, compiled_defaults.json's _generated line,
-- tests/integration/test_s299_jev_spend_ops_sample.py and docs/implementation-notes/S299-jev-spend-ops-sample.md.
--
-- Locks. The index build above; GRANT and COMMENT take a short lock on acp_shared.ops_sample (the 5-minute sampler's
-- INSERT waits at most lock_timeout); one INSERT ... ON CONFLICT and one UPDATE on shared.setting_definition (the definition
-- guard trigger allows the file's role, cis_owner). Re-runnable: IF NOT EXISTS, ON CONFLICT DO NOTHING, and the UPDATE
-- skips an equal row.
--
-- Rollback (a new forward migration, after the code is reverted): DROP INDEX shared.llm_call_log_typesafe_created_idx;
-- DELETE the key's value rows first, then the key; restore the old history_days description from CIS 499. Keep the
-- DELETE grant unless the retention kind is removed too (Dev had it before 504 through the default privileges).

BEGIN;
SET LOCAL lock_timeout = '5s';

CREATE INDEX IF NOT EXISTS llm_call_log_typesafe_created_idx
    ON shared.llm_call_log (created_at) INCLUDE (cost_usd)
    WHERE provider = 'typesafe';

COMMENT ON INDEX shared.llm_call_log_typesafe_created_idx IS
    'AA-838 (504): the Jev spend since the first top-up (shared/jev_credit.py JEV_SPEND_SQL), an index-only range scan';

GRANT DELETE ON acp_shared.ops_sample TO cis_app;

COMMENT ON TABLE acp_shared.ops_sample IS
    'AA-1140 (CIS 475): what the 5-minute status sampler (job kind ops_status_sample) saw: ECS service state, app '
    'health checks, job queue backlog, database role connections and XID age, firing alarms. One row per (kind, '
    'subject, sampled_at). Read by GET /admin/overview/status (uptime strip, queue chart, role / XID tiles). '
    'Retention (CIS 504, DM-7.1): the job kind retention_ops_sample deletes rows older than '
    'cis.retention.ops_sample_days (default 30), never inside the error budget window or the longest custom range of '
    'the status page; DRY RUN first.';

-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.retention.ops_sample_days", "app": "cis", "area": "retention", "label": "Status samples: days kept", "description": "Days a 5-minute status sample in acp_shared.ops_sample (ECS services, app health checks, job queues, the database and the firing alarms of the Ecosystem status page) is kept before the retention job retention_ops_sample deletes it. No archive and no rollup. The job never deletes inside the status page's own windows: the window in force is the largest of this value, the error budget window (cis.ops.status_slo_window_days) and the longest custom range (cis.ops.status_history_days). Changing it makes the next scheduled run a DRY RUN again.", "value_type": "int", "unit": "days", "min_value": 14, "max_value": 90, "allowed_values": null, "default_value": 30, "scope_kind": "platform", "impact": "low", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 30, "enforced": true, "guide": {"en": {"what": "Days each 5-minute status sample of the status page (service state, health checks, queues, database, alarms) is stored before it is deleted for good.", "raise": "Older status history stays available to look back at; the table keeps its rows (up to about 4,000 a day) for longer.", "lower": "Less history is stored. It never goes below the error budget window or the longest custom range of the status page: the larger of those is kept anyway.", "when": "Keep the default of 30 days, the error budget window of the status page. Raise it only together with a longer error budget window or for a dated incident review.", "example": "With the default of 30 days, a sample taken on 1 March is deleted by the first live run after 31 March."}, "vi": {"what": "Số ngày mỗi mẫu trạng thái 5 phút của trang trạng thái (dịch vụ, kiểm tra sức khoẻ, hàng đợi, database, cảnh báo) được lưu trước khi bị xoá hẳn.", "raise": "Giữ được lịch sử trạng thái cũ hơn để xem lại; bảng giữ các dòng (tối đa khoảng 4.000 dòng mỗi ngày) lâu hơn.", "lower": "Lưu ít lịch sử hơn. Không bao giờ thấp hơn cửa sổ ngân sách lỗi hay khoảng tuỳ chọn dài nhất của trang trạng thái: giá trị lớn hơn trong hai số đó vẫn được giữ.", "when": "Giữ mặc định 30 ngày, bằng cửa sổ ngân sách lỗi của trang trạng thái. Chỉ nâng cùng lúc với cửa sổ ngân sách lỗi dài hơn hoặc cho một đợt xem lại sự cố có hạn.", "example": "Với mặc định 30 ngày, mẫu lấy ngày 1/3 bị xoá ở lần chạy thật đầu tiên sau ngày 31/3."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

-- settings-edit:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted block)
CREATE TEMP TABLE IF NOT EXISTS m504_edit (key text PRIMARY KEY, doc jsonb NOT NULL) ON COMMIT DROP;
INSERT INTO m504_edit (key, doc)
SELECT e.doc ->> 'key', e.doc
  FROM jsonb_array_elements($edit$[
{"key": "cis.ops.status_history_days", "description": "On the Ecosystem status page (/admin/overview, api/services/ops_status/) a custom time range may start at most this many days back (and the 7 d preset needs at least 7). The ops samples are kept at least this many days: the retention job retention_ops_sample keeps the largest of its own window (cis.retention.ops_sample_days), this value and the error budget window. Mockup v2 default 14."}
]$edit$::jsonb) AS e (doc)
ON CONFLICT (key) DO UPDATE SET doc = EXCLUDED.doc;
-- settings-edit:end

UPDATE shared.setting_definition AS d
   SET description = e.doc ->> 'description'
  FROM m504_edit AS e
 WHERE d.key = e.key
   AND d.description IS DISTINCT FROM e.doc ->> 'description';

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('504', now(), 'AA-838: llm_call_log Jev spend partial index; ops_sample retention window setting')
ON CONFLICT (version) DO NOTHING;

COMMIT;
