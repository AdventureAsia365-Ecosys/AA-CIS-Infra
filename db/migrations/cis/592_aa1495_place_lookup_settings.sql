-- Migration 592: AA-1495 (S331) — the place lookup's four settings (CIS 407; tech lead S279: a limit or a switch is
-- a setting on Platform > Settings, never a code literal or an env var alone).
--
-- Why. Place names the lookup refused are asked again (POST /admin/places/relocate, mode relookup), and the lookup gets
-- two new rules. Both limits of the relookup and both switches are an administrator's to change, without a deploy.
--
-- What:
--   1. Four rows in shared.setting_definition (seed block below, read by scripts/settings/gen_compiled_defaults.py into
--      shared/settings/compiled_defaults.json in this PR), app cis, area content, scope platform, single approval, no
--      evidence, no env override, enforced (services/places/policy.py names the keys):
--        cis.places.relookup_max_names           integer 1-2000, default 400
--        cis.places.relookup_max_tours           integer 1-500, default 100
--        cis.places.town_search_enabled          on / off, default on
--        cis.places.partial_route_hint_enabled   on / off, default on
--      Each carries its plain label and its EN + VI operator guide (CIS 416 rule).
--   2. A post-check of the rows, and register 592.
--
-- Behaviour on apply. None for running code: the compiled defaults ship in this PR. No data changes. DM-6.1: no personal
-- data. DM-7.1: no new table.
--
-- Class: CONTRACT (root ADR 0017 decision 3; no migrate directive line): config rows INSERTed into an existing table and
-- a DO post-check. A settings seed ships with the code that reads it (the CIS 587 / 588 / 589 precedent), so no readiness
-- raise. Applied on Dev by Infra Migration Apply when every job table is idle (root ADR 0017a).
--
-- Number. Assigned at ship by tools/github/mig_number.py (root).
--
-- Locks. One INSERT ... ON CONFLICT of four rows. lock_timeout 5s. Idempotent, one transaction, self-registering.
--
-- Rollback (a NEW forward migration, after the readers are reverted): remove the keys' value rows, then the keys.

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF to_regclass('shared.setting_definition') IS NULL THEN
        RAISE EXCEPTION 'migration 592: shared.setting_definition missing (apply 407 first)';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                    WHERE table_schema = 'shared' AND table_name = 'setting_definition' AND column_name = 'guide') THEN
        RAISE EXCEPTION 'migration 592: shared.setting_definition.guide missing (apply 416 first)';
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
{"key": "cis.places.relookup_max_names", "app": "cis", "area": "content", "label": "Places: names one relookup puts back", "description": "The most place names one confirmed relookup puts back in the lookup queue. Names above it are counted as capped in the report and wait for the next report. Each name can cost a share of one model call and a few map search credits. Read by services/places/relookup.py through services/places/policy.py.", "value_type": "int", "unit": "names", "min_value": 1, "max_value": 2000, "allowed_values": null, "default_value": 400, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many unknown place names one confirmed relookup sends to the lookup again.", "raise": "A large country is done in fewer rounds; one round costs more and uses more of the daily map search credits.", "lower": "Each round is smaller and cheaper; a large country needs more rounds.", "when": "Raise it when the report says many names are capped and the cost shown is acceptable; lower it to try a few names first.", "example": "With the default of 400 and 530 unknown names, the first relookup takes 400 and the next report lists the other 130."}, "vi": {"what": "Một lần tra lại đã xác nhận đưa bao nhiêu tên địa điểm chưa nhận ra vào tra cứu lần nữa.", "raise": "Một nước lớn xong trong ít lượt hơn; mỗi lượt tốn hơn và dùng nhiều tín dụng tìm bản đồ trong ngày hơn.", "lower": "Mỗi lượt nhỏ và rẻ hơn; một nước lớn cần nhiều lượt hơn.", "when": "Tăng khi báo cáo cho biết nhiều tên bị cắt và chi phí hiển thị chấp nhận được; giảm để thử vài tên trước.", "example": "Với mặc định 400 và 530 tên chưa nhận ra, lượt đầu lấy 400 tên và báo cáo sau liệt kê 130 tên còn lại."}}},
{"key": "cis.places.relookup_max_tours", "app": "cis", "area": "content", "label": "Places: tours one relookup can list", "description": "The most tours one relookup request may name. A longer list is refused; a whole country needs no list. Read by api/routers/admin_places.py through services/places/policy.py.", "value_type": "int", "unit": "tours", "min_value": 1, "max_value": 500, "allowed_values": null, "default_value": 100, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "How many tours can be picked for one relookup of unknown places.", "raise": "A bigger batch of new tours fits in one request; its report is longer to read.", "lower": "Requests stay small; a large batch is split into several.", "when": "Raise it when an import brings more tours than one request takes; lower it to keep every report short.", "example": "With the default of 100, an import of 95 tours fits in one relookup; one of 140 tours needs two."}, "vi": {"what": "Một lần tra lại địa điểm chưa nhận ra được chọn bao nhiêu tour.", "raise": "Một lô tour mới lớn hơn vừa trong một yêu cầu; báo cáo dài hơn khi đọc.", "lower": "Yêu cầu nhỏ gọn; lô lớn phải chia thành nhiều lần.", "when": "Tăng khi một lần nhập có nhiều tour hơn mức một yêu cầu nhận; giảm để báo cáo luôn ngắn.", "example": "Với mặc định 100, một lần nhập 95 tour vừa trong một lượt tra lại; 140 tour cần hai lượt."}}},
{"key": "cis.places.town_search_enabled", "app": "cis", "area": "content", "label": "Places: search again among towns only", "description": "On: when the normal map search does not confirm a town, one more search asks for towns only, because shops or the district of the same name can fill the first results. The same name and distance checks judge the answer. Off: one search only. Read by services/places/pipeline.py through services/places/policy.py at the start of every lookup run.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": true, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Whether a town the normal map search misses is searched once more, among towns only.", "raise": "On: more towns get their point; a name that is not found uses up to two more map search credits.", "lower": "Off: fewer credits are used; a town hidden behind shops or a district of the same name stays without a point.", "when": "Keep it on. Turn it off if the daily map search credits run out, or if towns are placed wrongly.", "example": "With the default on, a town whose first three results are two hospitals and a district is found by the second search."}, "vi": {"what": "Thị trấn mà lượt tìm bản đồ thường bỏ sót có được tìm thêm một lần, chỉ trong các thị trấn, hay không.", "raise": "Bật: nhiều thị trấn có toạ độ hơn; một tên không tìm thấy dùng thêm tối đa hai tín dụng tìm bản đồ.", "lower": "Tắt: dùng ít tín dụng hơn; thị trấn bị các cửa hàng hoặc huyện cùng tên che mất thì vẫn chưa có toạ độ.", "when": "Nên để bật. Tắt khi tín dụng tìm bản đồ trong ngày bị hết, hoặc khi thị trấn bị đặt sai chỗ.", "example": "Với mặc định bật, một thị trấn có ba kết quả đầu là hai bệnh viện và một huyện sẽ được lượt tìm thứ hai thấy."}}},
{"key": "cis.places.partial_route_hint_enabled", "app": "cis", "area": "content", "label": "Places: accept a town when only part of the route is known", "description": "On: when the night of the day that uses a town is not on the map yet, the nights before and after may not refuse the town if the map search and the model agree on its point within 25 km. The place is flagged partial_route for a person to read. Off: such a town is refused when it is far from those nights. Sites are never accepted this way. Read by services/places/pipeline.py through services/places/policy.py at the start of every lookup run.", "value_type": "bool", "unit": null, "min_value": null, "max_value": null, "allowed_values": null, "default_value": true, "scope_kind": "platform", "impact": "low", "approval": "single", "evidence_required": false, "env_override": null, "cache_s": 60, "enforced": true, "guide": {"en": {"what": "Whether a town far from the nights before and after can be accepted when its own night is not on the map yet.", "raise": "On: towns reached by a flight or a long drive get their point, each flagged for a person to read.", "lower": "Off: such a town stays without a point, and so do the sites around it.", "when": "Keep it on while new countries are loaded. Turn it off if flagged towns turn out to be a town of the same name elsewhere.", "example": "With the default on, a town 360 km after the last known night is accepted when two sources put it in the same spot."}, "vi": {"what": "Thị trấn ở xa các đêm trước và sau có được nhận khi đêm của chính nó chưa có trên bản đồ hay không.", "raise": "Bật: thị trấn tới bằng chuyến bay hoặc chặng xe dài có toạ độ, mỗi nơi đều gắn cờ để người đọc lại.", "lower": "Tắt: thị trấn như vậy vẫn chưa có toạ độ, và các điểm tham quan quanh nó cũng vậy.", "when": "Nên để bật khi đang nạp nước mới. Tắt khi các thị trấn gắn cờ hoá ra là nơi trùng tên ở chỗ khác.", "example": "Với mặc định bật, một thị trấn cách đêm đã biết gần nhất 360 km được nhận khi hai nguồn cùng đặt nó ở một chỗ."}}}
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
         WHERE key IN ('cis.places.relookup_max_names',
                       'cis.places.relookup_max_tours',
                       'cis.places.town_search_enabled',
                       'cis.places.partial_route_hint_enabled')
           AND app = 'cis' AND approval = 'single' AND enforced
           AND shared.setting_guide_complete(guide)) <> 4 THEN
        RAISE EXCEPTION 'migration 592: the four place settings are not the rows of this file';
    END IF;
END $$;

INSERT INTO shared.schema_versions (version, applied_at, description)
VALUES ('592', now(), 'AA-1495: four settings cis.places.* (relookup of unknown place names, towns-only search, partial route)')
ON CONFLICT (version) DO NOTHING;

COMMIT;
