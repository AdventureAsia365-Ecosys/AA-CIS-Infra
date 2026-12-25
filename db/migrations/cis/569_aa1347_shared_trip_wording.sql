-- Migration 569: AA-1347 (S322) — the wording of TripPlanner's shared trip page as a setting (CIS 407; tech lead S279:
-- customer-visible sales wording is edited on Platform > Settings, never only in code).
--
-- Why. AA-TripPlanner-Web reads tripplanner.shared_trip.wording through catalog.v_app_settings_v1 (CIS 415) and serves its
-- code default while the key is missing, so today nobody can change these words in the admin.
--
-- What:
--   1. One row in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app tripplanner, area planner, scope platform, maker_checker,
--      no env override, enforced, with its EN + VI guide:
--        tripplanner.shared_trip.wording   json, eight lines; default = SHARED_TRIP_WORDING of TripPlanner's
--                                          backend/config.py
--   2. A post-check of the row, and register 569.
--
-- Behaviour on apply. None: the default equals the words TripPlanner already serves. The shape is checked by
-- api/services/tp_shared_trip_setting.py on every proposal and approval, and again by TripPlanner when it reads.
-- DM-6.1: no personal data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a config row INSERTed into an existing table and
-- a DO post-check, applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a).
--
-- Settings Lint. The key's reader is TripPlanner; the CIS dead-setting rule looks at app cis keys only.
--
-- Number. Assigned at ship by tools/github/mig_number.py (root).
--
-- Locks. One INSERT ... ON CONFLICT of one row. lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration): remove the key's value rows, then the key; TripPlanner then serves its default.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 569: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 569: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "tripplanner.shared_trip.wording", "app": "tripplanner", "area": "planner", "label": "TripPlanner: wording of the shared trip page", "description": "The button, the line under it and the link preview (title, description) of a shared trip page. Four agency_ lines serve an agency's planner, where {agency} is replaced by its name; four own_ lines serve Adventure Asia's planner and take no placeholder. All eight lines are required, each one line: actions at most 40 characters, preview titles 70, notes and preview descriptions 200. An agency_ line never names Adventure Asia. Read by AA-TripPlanner-Web (backend/shared/settings.py, GET /browse/planner-settings) through catalog.v_app_settings_v1; a value it refuses serves the default.", "value_type": "json", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": {"agency_action": "Contact {agency}", "agency_note": "Opens this trip in the planner, where you send it to {agency} with your contact details.", "agency_preview_title": "Shared trip plan · {agency}", "agency_preview_description": "A trip plan day by day: see the stops on a map and contact {agency} about it.", "own_action": "Send to your agency", "own_note": "Opens this trip in the planner, where you can change it and pass it to your travel agency.", "own_preview_title": "Shared trip plan · Adventure Asia", "own_preview_description": "A trip plan built from real Adventure Asia tours, shared read-only: see the stops on a map, day by day."}, "scope_kind": "platform", "impact": "medium", "approval": "maker_checker", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "The words a person sees when they open a trip someone shared with them, and in the link preview of a chat app.", "raise": "Not a number. Longer lines say more, but a button holds at most 40 characters and chat apps cut long previews.", "lower": "Not a number. Shorter lines are easier to read on a phone; no line can be left empty.", "when": "Change it when the next step for the person who receives a trip should be worded differently. Keep {agency} where the agency's name belongs.", "example": "With the default, the button on the planner of an agency called Blue Lotus Travel reads \"Contact Blue Lotus Travel\"."}, "vi": {"what": "Câu chữ người nhận thấy khi mở một chuyến đi được chia sẻ, và trong phần xem trước của link ở ứng dụng chat.", "raise": "Không phải con số. Câu dài hơn nói được nhiều hơn, nhưng nút chỉ chứa tối đa 40 ký tự và ứng dụng chat cắt phần xem trước dài.", "lower": "Không phải con số. Câu ngắn hơn dễ đọc trên điện thoại; không dòng nào được để trống.", "when": "Đổi khi muốn diễn đạt khác bước tiếp theo của người nhận chuyến đi. Giữ {agency} ở chỗ cần tên đại lý.", "example": "Với mặc định, nút trên planner của đại lý tên Blue Lotus Travel là \"Contact Blue Lotus Travel\"."}}}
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
                    WHERE key = 'tripplanner.shared_trip.wording' AND app = 'tripplanner' AND value_type = 'json'
                      AND scope_kind = 'platform' AND approval = 'maker_checker' AND enforced
                      AND shared.setting_guide_complete(guide)) THEN
        RAISE EXCEPTION 'migration 569: tripplanner.shared_trip.wording is not the row of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('569', now(), 'AA-1347: tripplanner.shared_trip.wording (the wording of the shared trip page)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
