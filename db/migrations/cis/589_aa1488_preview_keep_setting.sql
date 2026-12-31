-- Migration 589: AA-1488 (S329) — how long the result of an import preview is kept, as a setting (CIS 407; tech lead
-- S279: a limit is a setting on Platform › Settings, never a code literal or an env var alone).
--
-- Why. The preview of an import runs as a job now, and its result (every row of the file, net prices included) waits on
-- the job row until the page reads it. It needs an end date of its own, shorter than the 30 days of a job row.
--
-- What:
--   1. One row in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, single approval, no
--      evidence, no env override, enforced (services/ingestion/policy.py names the key):
--        cis.content.upload.preview_keep_hours   integer 1-168, default 24
--      It carries its plain label and its EN + VI operator guide (CIS 416 rule).
--   2. A post-check of the row, and register 589.
--
-- Behaviour on apply. None for running code: the compiled default ships in this PR. No data changes. DM-6.1: no personal
-- data. DM-7.1: no new table (the result is shared.job.result; retention_job stays its outer limit).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a config row INSERTed into an existing table and
-- a DO post-check. A settings seed ships with the code that reads it (the CIS 583 / 587 / 588 precedent), so no readiness raise.
-- Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a).
--
-- Number. Assigned at ship by tools/github/mig_number.py (root).
--
-- Locks. One INSERT ... ON CONFLICT of one row. lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the reader is reverted): remove the key's value rows, then the key.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 589: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 589: shared.setting_definition.guide missing (apply 416 first)';
    END IF;
END $$;

-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.content.upload.preview_keep_hours", "app": "cis", "area": "content", "label": "Import tours: hours a preview is kept", "description": "The number of hours after which the result of a finished import preview is dropped. The result holds every row of the file, the supplier's net prices included. Until then the page can open it again after a reload; later the file is read again. The uploaded file and a saved import are not affected. Read by services/ingestion/import_jobs.py through services/ingestion/policy.py.", "value_type": "int", "unit": "hours", "min_value": 1, "max_value": 168, "allowed_values": null, "default_value": 24, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How long the result of an import preview can be opened again without reading the file a second time.", "raise": "Staff can come back to a preview later; the rows with net prices stay in the job list longer.", "lower": "The rows with net prices go sooner; after that the page asks to read the file again.", "when": "Raise it when staff check a long tab over several days; lower it when nobody comes back to a preview.", "example": "With the default of 24, a preview finished on Monday at 09:00 can be opened until Tuesday at 09:00."}, "vi": {"what": "Kết quả xem trước của một lần nhập còn mở lại được bao lâu mà không phải đọc lại file.", "raise": "Nhân viên quay lại bản xem trước muộn hơn vẫn được; các dòng có giá net nằm trong danh sách job lâu hơn.", "lower": "Các dòng có giá net được xoá sớm hơn; sau đó trang yêu cầu đọc lại file.", "when": "Tăng khi nhân viên kiểm một tab dài trong nhiều ngày; giảm khi không ai quay lại bản xem trước.", "example": "Với mặc định 24, bản xem trước xong lúc 09:00 thứ Hai mở lại được đến 09:00 thứ Ba."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

DO $$
BEGIN
    IF (SELECT count(*) FROM shared.setting_definition
         WHERE key IN ('cis.content.upload.preview_keep_hours')
           AND app = 'cis' AND approval = 'single' AND enforced
           AND shared.setting_guide_complete(guide)) <> 1 THEN
        RAISE EXCEPTION 'migration 589: the preview keep setting is not the row of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('589', now(), 'AA-1488: the setting cis.content.upload.preview_keep_hours (how long an import preview is kept)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
