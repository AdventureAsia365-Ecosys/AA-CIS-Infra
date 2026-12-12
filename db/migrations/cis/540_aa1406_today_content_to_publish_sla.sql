-- Migration 540: AA-1406 (S312; root ADR 0025 "Today inbox", decision 2 rule 5) — the time the new Today queue
-- content_to_publish ("Sent for your approval": tour wording a writer sent for approval and open tour fact drafts)
-- may wait before the CIS Today page shows its items as late, as a setting in the platform settings registry (CIS 407;
-- tech lead S279: a threshold is a setting on Platform › Settings, never a code literal). Same area, shape and guide
-- as the nine keys of CIS 531 (AA-1254).
--
-- Why. Every counted approve / do tile of Today has its wait-time key (api/services/today_settings.py; the guard
-- tests/unit/test_aa1254_open_items.py). AA-1406 adds the counted approve tile content_to_publish; without a key its
-- items would never show as late, so content a writer sent could wait unseen.
--
-- What:
--   1. One row in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area today, int hours 1-720, scope platform,
--      single approval, no evidence, no env override, enforced (api/services/today_settings.py names the key, the
--      settings-lint reader check):
--        cis.today.sla_hours_content_to_publish   48 (the approver's other content queue, review_waiting, is 48)
--      Plain label and EN + VI operator guide (CIS 416 rule).
--   2. A post-check of the row, and register 540.
--
-- Behaviour on apply. None for running code: the reader ships with this file in the AA-1406 PR and serves the compiled
-- default (48) until the row exists; an administrator's value applies once the row is here. No data changes.
-- DM-6.1: no personal data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a config row INSERTed into an existing table.
-- Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a). Shipped WITH its reader in one
-- PR (CIS 458 / 539 pattern of a settings seed: the reader falls back to the compiled default, so no readiness raise).
--
-- Number. 540 on 12/12/2026: CIS main max is 539 (AA-1273). If the owner main max + 1 differs at merge, renumber:
-- git grep '540_' and "'540'" (this file, compiled_defaults.json's _generated line, api/services/today_settings.py,
-- docs/implementation-notes/AA-1406.md, tests/integration/test_aa1406_migration_540.py).
--
-- Locks. One INSERT ... ON CONFLICT of one row (the definition guard trigger allows the file's role, cis_owner).
-- lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the reader is reverted): remove the key's value rows, then the key.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 540: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 540: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "cis.today.sla_hours_content_to_publish", "app": "cis", "area": "today", "label": "Today: time allowed for \"Sent for your approval\" (hours)", "description": "How long an item of the My work / Today queue content_to_publish (tour wording a writer sent for approval and open tour fact drafts) may wait before Today shows it as late. The item's due time is when it entered the queue (sent for approval, or the fact draft created) plus this many hours; Today puts it in the Late band once that time has passed and in the Due today band when it falls before 23:59 ICT today. It changes only how Today sorts and colours the rows: the count, the list page and every approval rule stay as they are. Read by api/services/today_settings.py. 1-720 hours.", "value_type": "int", "unit": "hours", "min_value": 1, "max_value": 720, "allowed_values": null, "default_value": 48, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many hours tour content sent for approval (Today > Sent for your approval) may wait before the Today page shows it as late.", "raise": "Items stay in their normal band longer before they turn red: a calmer page, but slow items are noticed later.", "lower": "Items turn late sooner and rise to the top of Today: problems show earlier, but more rows are red at once.", "when": "Raise it when the approver cannot reach this queue as fast and the red rows hide what is really urgent; lower it when sent tour content waits too long unseen.", "example": "With the default of 48 hours, tour wording sent for approval at 09:00 on Monday shows as late 48 hours later."}, "vi": {"what": "Nội dung tour đã gửi duyệt (Today > Chờ bạn duyệt) được chờ bao nhiêu giờ trước khi trang Today báo trễ.", "raise": "Mục ở lâu hơn trong nhóm bình thường trước khi chuyển đỏ: trang yên hơn, nhưng việc chậm được thấy muộn hơn.", "lower": "Mục chuyển trễ sớm hơn và lên đầu trang Today: vấn đề lộ ra sớm hơn, nhưng nhiều dòng đỏ cùng lúc hơn.", "when": "Tăng khi người duyệt không kịp xử lý hàng này và các dòng đỏ che mất việc thật sự gấp; giảm khi nội dung tour đã gửi chờ quá lâu mà không ai thấy.", "example": "Với mặc định 48 giờ, nội dung tour gửi duyệt lúc 09:00 thứ Hai sẽ báo trễ sau 48 giờ."}}}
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
                    WHERE key IN ('cis.today.sla_hours_content_to_publish')
                      AND app = 'cis' AND area = 'today' AND value_type = 'int' AND approval = 'single' AND enforced
                      AND min_value = 1 AND max_value = 720 AND default_value = '48'::jsonb
                      AND shared.setting_guide_complete(guide)) THEN
        RAISE EXCEPTION 'migration 540: the content_to_publish wait-time setting is not the row of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('540', now(), 'AA-1406: Today wait-time setting cis.today.sla_hours_content_to_publish')
ON CONFLICT (version) DO NOTHING;

COMMIT;
