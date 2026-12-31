-- Migration 588: AA-1494 (S329) — how long an import can be undone, as a setting (CIS 407; tech lead S279: a limit is a
-- setting on Platform › Settings, never a code literal or an env var alone).
--
-- Why. The import history offers Undo this import. After some weeks an import is part of the catalogue, so the offer ends.
--
-- What:
--   1. One row in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, single approval, no
--      evidence, no env override, enforced (services/ingestion/policy.py names the key):
--        cis.content.upload.undo_days   integer 0-365, default 30 (0 = the undo is off)
--      It carries its plain label and its EN + VI operator guide (CIS 416 rule).
--   2. A post-check of the row, and register 588.
--
-- Behaviour on apply. None for running code: the compiled default ships in this PR. No data changes. DM-6.1: no personal
-- data. DM-7.1: no new table (the lines of an import live in shared.pipeline_runs.ingest_details, which exists).
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a config row INSERTed into an existing table and
-- a DO post-check. A settings seed ships with the code that reads it (the CIS 570 / 583 / 587 precedent), so no readiness raise.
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
        RAISE EXCEPTION 'migration 588: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 588: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "cis.content.upload.undo_days", "app": "cis", "area": "content", "label": "Import tours: days an import can be undone", "description": "The number of days after a tour import in which the import history offers Undo this import. The undo removes only the new tours of that import that nobody rewrote, edited or published. 0 switches the undo off. Read by services/ingestion/import_undo.py through services/ingestion/policy.py.", "value_type": "int", "unit": "days", "min_value": 0, "max_value": 365, "allowed_values": null, "default_value": 30, "scope_kind": "platform", "impact": "medium", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How long after an import staff can take back all its untouched new tours in one step.", "raise": "An old import can still be undone; more time has passed in which somebody may rely on its tours.", "lower": "A wrong import has to be found sooner; after that its tours are deleted one by one. 0 switches the undo off.", "when": "Raise it when wrong imports are found late; lower it when old imports should stay as they are.", "example": "With the default of 30, an import of 1 June can be undone until 1 July."}, "vi": {"what": "Sau khi nhập bao lâu thì nhân viên còn gỡ được một lần tất cả tour mới chưa ai đụng tới của lần nhập đó.", "raise": "Lần nhập cũ vẫn hoàn tác được; thời gian dài hơn nên có thể đã có người dùng tới các tour đó.", "lower": "Phải phát hiện lần nhập sai sớm hơn; quá hạn thì xoá từng tour. Đặt 0 là tắt hoàn tác.", "when": "Tăng khi lần nhập sai thường được phát hiện muộn; giảm khi muốn giữ nguyên các lần nhập cũ.", "example": "Với mặc định 30, lần nhập ngày 1/6 hoàn tác được đến ngày 1/7."}}}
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
         WHERE key IN ('cis.content.upload.undo_days')
           AND app = 'cis' AND approval = 'single' AND enforced
           AND shared.setting_guide_complete(guide)) <> 1 THEN
        RAISE EXCEPTION 'migration 588: the import undo setting is not the row of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('588', now(), 'AA-1494: the setting cis.content.upload.undo_days (how long a tour import can be undone)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
