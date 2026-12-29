-- Migration 582: AA-1300 (S327) — how many Needs-attention rows the Now tab of the Ecosystem status page lists before
-- "Show all", as a setting (CIS 407; tech lead S279: a limit is a setting on Platform › Settings, never a code literal).
--
-- What:
--   1. One row in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR): cis.ops.status_now_items, app cis, area ops, int 1-20,
--      default 3, scope platform, maker-checker like the other limits of the page. Label and EN + VI guide (CIS 416).
--   2. A post-check of the row, and register 582.
--
-- Behaviour on apply. None for running code: no value row is seeded, and the code shipped with this file serves the
-- compiled default until the row exists. DM-6.1: no personal data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a config row INSERTed into an existing table and
-- a DO post-check. A settings seed ships with the code that reads it (the CIS 579 / 581 precedent), so no readiness
-- raise. Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a).
--
-- Number. Assigned at ship by tools/github/mig_number.py (root).
--
-- Locks. One INSERT ... ON CONFLICT of one row. lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback: revert the reader and leave the row (an unread key changes nothing; its value rows are append-only).

BEGIN;
SET LOCAL lock_timeout = '5s';

-- settings-seed:begin (scripts/settings/gen_compiled_defaults.py reads the JSON array of the dollar-quoted seed)
INSERT INTO shared.setting_definition
    (key, app, area, label, description, value_type, unit, min_value, max_value, allowed_values, default_value,
     scope_kind, impact, approval, evidence_required, env_override, cache_s, enforced, guide)
SELECT s.key, s.app, s.area, s.label, s.description, s.value_type, s.unit, s.min_value, s.max_value, s.allowed_values,
       s.default_value, s.scope_kind, s.impact, s.approval, s.evidence_required, s.env_override, s.cache_s, s.enforced,
       s.guide
  FROM jsonb_to_recordset($seed$
[
{"key": "cis.ops.status_now_items", "app": "cis", "area": "ops", "label": "Status page: attention rows shown first", "description": "On the Now tab of the Ecosystem status page (/admin/overview, api/services/ops_status/) the Needs attention list shows this many rows, the most severe first, before the \"Show all\" button. The headline always counts every item, so a row that is not shown is never a hidden problem. Default 3.", "value_type": "int", "unit": "rows", "min_value": 1, "max_value": 20, "allowed_values": null, "default_value": 3, "scope_kind": "platform", "impact": "low", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many attention rows the Now tab shows before \"Show all\".", "raise": "More problems are visible at once; the page may need scrolling on a laptop screen.", "lower": "The page stays short; the other rows are one click away.", "when": "Keep 3; raise it when people on duty open the full list every time.", "example": "With the default 3 and 7 open items, the headline says 7, three rows show and the button opens all 7."}, "vi": {"what": "Tab Now hiện bao nhiêu dòng cần chú ý trước nút \"Hiện tất cả\".", "raise": "Thấy nhiều vấn đề cùng lúc hơn; trên màn hình laptop có thể phải cuộn trang.", "lower": "Trang ngắn gọn; các dòng còn lại cách một cú nhấp.", "when": "Giữ 3; tăng khi người trực lần nào cũng phải mở danh sách đầy đủ.", "example": "Với mặc định 3 và 7 mục đang mở, tiêu đề ghi 7, ba dòng hiện ra và nút bấm mở đủ 7 mục."}}}
]
$seed$::jsonb) AS s (key text, app text, area text, label text, description text, value_type text, unit text,
                      min_value numeric, max_value numeric, allowed_values jsonb, default_value jsonb, scope_kind text,
                      impact text, approval text, evidence_required boolean, env_override text, cache_s integer,
                      enforced boolean, guide jsonb)
ON CONFLICT (key) DO NOTHING;
-- settings-seed:end

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM shared.setting_definition
                    WHERE key = 'cis.ops.status_now_items' AND app = 'cis' AND area = 'ops' AND value_type = 'int'
                      AND min_value = 1 AND max_value = 20 AND approval = 'maker_checker' AND enforced
                      AND shared.setting_guide_complete(guide)) THEN
        RAISE EXCEPTION 'migration 582: cis.ops.status_now_items is not the row of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('582', now(), 'AA-1300: cis.ops.status_now_items, the attention rows the status page shows first')
ON CONFLICT (version) DO NOTHING;

COMMIT;
