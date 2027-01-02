-- Migration 593: AA-1495 (S331) — the distance at which a place's point and the model's hint disagree (CIS 407; tech
-- lead S279: a limit is a setting on Platform > Settings, never a code literal or an env var alone).
--
-- Why. A place name was accepted on the tour's route alone, so a place of the same name hundreds of km away could take
-- it. The model's point was stored and never compared.
--
-- What:
--   1. One row in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, single approval, no
--      evidence, no env override, enforced (services/places/policy.py names the key):
--        cis.places.hint_conflict_km   integer 25-500 km, default 30
--      The minimum is the distance at which the map search and the model are said to agree (25 km). The row carries its
--      plain label and its EN + VI operator guide (CIS 416 rule).
--   2. A post-check of the row, and register 593.
--
-- Behaviour on apply. None for running code: the compiled default ships in this PR. No data changes. DM-6.1: no personal
-- data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): a config row INSERTed into an existing table and
-- a DO post-check. A settings seed ships with the code that reads it (the CIS 587 / 592 precedent), so no readiness
-- raise. Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a).
--
-- Locks. One INSERT ... ON CONFLICT of one row. lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the readers are reverted): remove the key's value rows, then the key.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 593: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 593: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "cis.places.hint_conflict_km", "app": "cis", "area": "content", "label": "Places: distance at which two sources disagree", "description": "The distance in km between the point of a place on the map and the point the model expected, over which the two disagree. In a lookup, a map search result farther than this is not accepted only because the tour's route passes there: the place is searched once more near the expected point, and stays without a pin when nothing fits both. Places already on the map are listed in Places > To fix; they are never hidden or moved by this. Twice the distance for a lake, a park, a valley or a region; lines are not checked. Read by services/places/pipeline.py, hint_recheck.py and validity.py through services/places/policy.py.", "value_type": "int", "unit": "km", "min_value": 25, "max_value": 500, "allowed_values": null, "default_value": 30, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How far a place on the map may be from the point the model expected before the two are said to disagree.", "raise": "Fewer places are listed and fewer new names are refused; a pin in the wrong town nearby can pass unseen.", "lower": "More wrong pins are listed; more right ones are too, and more new names stay without a pin.", "when": "Raise it when most of the listed pins turn out to be right; lower it when a wrong pin closer than this is found.", "example": "With the default of 30, a market placed 39 km south of its town is listed; a monastery placed 24 km away in the next village is not."}, "vi": {"what": "Địa điểm trên bản đồ được cách điểm mô hình dự kiến bao xa trước khi coi là hai nguồn không khớp.", "raise": "Ít địa điểm bị liệt kê và ít tên mới bị từ chối hơn; điểm ghim nhầm sang thị trấn gần đó có thể bị bỏ sót.", "lower": "Nhiều điểm ghim sai được liệt kê hơn; cả điểm đúng cũng nhiều hơn, và nhiều tên mới chưa có điểm ghim.", "when": "Tăng khi phần lớn điểm ghim bị liệt kê hoá ra là đúng; giảm khi gặp điểm ghim sai ở gần hơn mức này.", "example": "Với mặc định 30, một khu chợ bị đặt cách thị trấn 39 km về phía nam sẽ được liệt kê; một tu viện đặt cách 24 km ở làng bên thì không."}}}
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
                    WHERE key = 'cis.places.hint_conflict_km' AND app = 'cis' AND approval = 'single' AND enforced
                      AND shared.setting_guide_complete(guide)) THEN
        RAISE EXCEPTION 'migration 593: the setting is not the row of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('593', now(), 'AA-1495: setting cis.places.hint_conflict_km (distance at which a place and its hint disagree)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
